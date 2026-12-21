import Foundation
import CryptoKit

/// Retain data, not language-specific labels, so a visible balance can be
/// relabelled without repeating the network request or changing its identity.
enum ProviderBalanceResult: Equatable, Sendable {
    case value(String)
    case credits(remaining: String, total: String)

    @MainActor var localizedText: String {
        switch self {
        case .value(let value): return value
        case .credits(let remaining, let total):
            return L10n.format("剩余 %@ · 总额 %@", [remaining, total])
        }
    }
}

struct ChatRequestImage: Sendable {
    let mimeType: String
    let base64Data: String
}

struct ChatRequestMessage: @unchecked Sendable {
    let role: String
    let content: String
    let images: [ChatRequestImage]
    let imageGenerationReferences: [ChatRequestImage]
    let toolCallsJSON: [[String: Any]]?
    let toolCallID: String?
    let reasoning: String?
    let reasoningDetailsJSON: [[String: Any]]?
    let contentBlocks: [[String: Any]]?
    let functionCalls: [(String, [String: Any])]?
    let functionResponses: [(String, String)]?
    let geminiFunctionIDs: [String?]?
    /// Provider output retained only for the active tool loop, including opaque signatures.
    let responseItems: [[String: Any]]?
    let geminiParts: [[String: Any]]?
    let mistralEntries: [[String: Any]]?

    init(
        role: String,
        content: String,
        images: [ChatRequestImage] = [],
        imageGenerationReferences: [ChatRequestImage] = [],
        toolCallsJSON: [[String: Any]]? = nil,
        toolCallID: String? = nil,
        reasoning: String? = nil,
        reasoningDetailsJSON: [[String: Any]]? = nil,
        contentBlocks: [[String: Any]]? = nil,
        functionCalls: [(String, [String: Any])]? = nil,
        functionResponses: [(String, String)]? = nil,
        geminiFunctionIDs: [String?]? = nil,
        responseItems: [[String: Any]]? = nil,
        geminiParts: [[String: Any]]? = nil,
        mistralEntries: [[String: Any]]? = nil
    ) {
        self.role = role
        self.content = content
        self.images = images
        self.imageGenerationReferences = imageGenerationReferences
        self.toolCallsJSON = toolCallsJSON
        self.toolCallID = toolCallID
        self.reasoning = reasoning
        self.reasoningDetailsJSON = reasoningDetailsJSON
        self.contentBlocks = contentBlocks
        self.functionCalls = functionCalls
        self.functionResponses = functionResponses
        self.geminiFunctionIDs = geminiFunctionIDs
        self.responseItems = responseItems
        self.geminiParts = geminiParts
        self.mistralEntries = mistralEntries
    }
}

struct ChatRequestOptions: @unchecked Sendable {
    var systemPrompt: String?
    var temperature: Double?
    var topP: Double?
    var maxTokens: Int?
    /// nil/0 = 不显式开启思考；-1 = 自动；>0 = 自定义预算。
    var thinkingBudget: Int?
    /// Tool definitions (function calling). Each element is a tool spec dict.
    var tools: [[String: Any]]?
    /// Enable server-side web search for this assistant request.
    var builtInSearch: Bool
    /// The chat model supplies a hosted image tool when no image-model override is active.
    var builtInImageGeneration: Bool
    /// Selecting an external generator disables extra image output from a chat model.
    var externalImageGeneration: Bool
    /// Stable conversation identity for provider-side sticky routing and prompt caching.
    var sessionID: String?
    /// Leave auxiliary calls such as OCR and title generation on the session default.
    var idleTimeout: TimeInterval?
    var requireCompleteSummary: Bool

    func makeStreamRequest(url: URL) -> URLRequest {
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        if let idleTimeout { request.timeoutInterval = idleTimeout }
        return request
    }

    // Claude requires an output allowance above the thinking budget.
    var claudeTokenLimits: (budget: Int, output: Int) {
        let headroom = 1024
        let ceiling = ProviderConfiguration.defaultAssistantOutputTokenMaximum
        let configured = thinkingBudget ?? 0
        let budget = min(configured > 0 ? configured : 4096, ceiling - headroom)
        let output = min(maxTokens ?? 4096, ceiling)
        return (budget, configured == 0 ? output : max(output, budget + headroom))
    }

    init(
        systemPrompt: String? = nil,
        temperature: Double? = nil,
        topP: Double? = nil,
        maxTokens: Int? = nil,
        thinkingBudget: Int? = nil,
        tools: [[String: Any]]? = nil,
        builtInSearch: Bool = false,
        builtInImageGeneration: Bool = false,
        externalImageGeneration: Bool = false,
        sessionID: String? = nil,
        idleTimeout: TimeInterval? = nil,
        requireCompleteSummary: Bool = false
    ) {
        self.systemPrompt = systemPrompt
        self.temperature = temperature
        self.topP = topP
        // Older assistant profiles can persist a disabled output limit as zero.
        self.maxTokens = maxTokens.flatMap { $0 > 0 ? $0 : nil }
        self.thinkingBudget = thinkingBudget
        self.tools = tools
        self.builtInSearch = builtInSearch
        self.builtInImageGeneration = builtInImageGeneration
        self.externalImageGeneration = externalImageGeneration
        self.sessionID = sessionID
        self.idleTimeout = idleTimeout
        self.requireCompleteSummary = requireCompleteSummary
    }
}

/// URLSession transfers ownership of its downloaded file to the caller.
final class GeneratedChatFile: Sendable {
    let url: URL
    let name: String
    let mimeType: String?
    let byteCount: Int

    init(url: URL, name: String, mimeType: String?, byteCount: Int) {
        self.url = url
        self.name = name
        self.mimeType = mimeType
        self.byteCount = byteCount
    }

    deinit { try? FileManager.default.removeItem(at: url) }
}

private final class MistralFileTransfer: NSObject, URLSessionDownloadDelegate {
    static let delegate = MistralFileTransfer()
    static let maximumBytes = 25_000_000

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didFinishDownloadingTo location: URL) {}

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didWriteData bytesWritten: Int64, totalBytesWritten: Int64,
                    totalBytesExpectedToWrite: Int64) {
        if max(totalBytesWritten, totalBytesExpectedToWrite) > Self.maximumBytes {
            downloadTask.cancel()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        guard let target = request.url, target.scheme?.lowercased() == "https" else {
            completionHandler(nil)
            return
        }
        // Only the file metadata request carries provider and model headers.
        let origin = task.originalRequest?.url
        let sameOrigin = origin?.scheme?.lowercased() == target.scheme?.lowercased()
            && origin?.host?.lowercased() == target.host?.lowercased()
            && (origin?.port ?? 443) == (target.port ?? 443)
        completionHandler(task is URLSessionDownloadTask || sameOrigin ? request : nil)
    }
}

enum ChatStreamEvent: @unchecked Sendable {
    case text(String)
    case reasoning(String)
    case usage(StreamUsage)
    case nativeSearch(NativeSearchSummary)
    // Name only. Never pass this hint to the executor, prompt or store.
    case preparingTool(Int, String)
    case toolCalls([ToolCallInfo])
    case toolResults([ToolResultInfo])
    case generatedImage(Data, mimeType: String)
    case generatedFile(GeneratedChatFile)
    case imageGenerationProgress(String)

    var containsReplyContent: Bool {
        switch self {
        case .text(let value), .reasoning(let value):
            return !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        case .generatedFile: return true
        case .generatedImage(let data, _): return !data.isEmpty
        case .toolCalls(let calls): return !calls.isEmpty
        case .toolResults(let results): return !results.isEmpty
        case .usage, .nativeSearch, .imageGenerationProgress, .preparingTool: return false
        }
    }

    var deliversImmediately: Bool {
        switch self {
        case .imageGenerationProgress, .generatedImage, .generatedFile: return true
        default: return false
        }
    }
}

/// Chat Completions image outputs live beside content, including text-free replies.
/// Each stream owns its decoder; repeated final snapshots must not duplicate files.
struct ChatImageStreamDecoder {
    private var emittedDigests = Set<String>()

    mutating func events(from object: [String: Any]) throws -> [ChatStreamEvent] {
        if let error = object["error"] as? [String: Any] {
            throw AIChatServiceError.providerStreamError(error["message"] as? String ?? "服务商中断了回复")
        }
        guard let choice = (object["choices"] as? [[String: Any]])?.first else { return [] }
        let message = choice["delta"] as? [String: Any] ?? choice["message"] as? [String: Any] ?? [:]
        guard let rawImages = message["images"], !(rawImages is NSNull) else { return [] }
        guard let images = rawImages as? [[String: Any]] else {
            throw AIChatServiceError.invalidGeneratedImage
        }
        var events: [ChatStreamEvent] = []
        for image in images {
            guard let imageURL = image["image_url"] as? [String: Any],
                  let value = imageURL["url"] as? String,
                  value.hasPrefix("data:image/"),
                  let comma = value.firstIndex(of: ",") else {
                throw AIChatServiceError.invalidGeneratedImage
            }
            let header = value[..<comma].dropFirst(5).split(separator: ";")
            guard header.count == 2, header[1] == "base64",
                  let data = Data(base64Encoded: String(value[value.index(after: comma)...])),
                  !data.isEmpty else { throw AIChatServiceError.invalidGeneratedImage }
            let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
            guard emittedDigests.insert(digest).inserted else { continue }
            events.append(.generatedImage(data, mimeType: String(header[0])))
        }
        return events
    }
}

struct StreamUsage: Sendable {
    var promptTokens: Int?
    var completionTokens: Int?
    var cachedTokens: Int? = nil
    var cacheWriteTokens: Int? = nil
    var cacheWrite30mTokens: Int? = nil
    var cacheWrite12hTokens: Int? = nil
    var totalTokens: Int?
}

enum AIChatServiceError: LocalizedError {
    case invalidURL
    case missingAPIKey
    case httpStatus(Int, String?)
    case invalidResponse
    case emptyResponse
    case incompleteReply
    case invalidGeneratedImage
    case incompleteToolCall
    case textOutputUnsupported
    case generatedImageSaveFailed
    case providerStreamError(String)
    case imageRequestTimedOut(Int)
    case unsupportedBuiltInSearch
    case searchServiceNotConfigured
    case clientSearchNotSupported

    var errorDescription: String? {
        switch self {
        case .searchServiceNotConfigured: ErrorLocalization.lookup("请先在设置中配置应用搜索服务，或在助手设置中选择模型内置搜索。")
        case .clientSearchNotSupported: ErrorLocalization.lookup("此模型未启用工具调用，无法使用应用搜索服务。请检查模型能力设置，或选择支持内置搜索的模型。")
        case .unsupportedBuiltInSearch: ErrorLocalization.lookup("当前接口暂无法使用模型内置搜索。请改用应用搜索服务，或切换到支持此功能的模型与接口。")
        case .invalidURL: ErrorLocalization.lookup("服务商地址无效")
        case .missingAPIKey: ErrorLocalization.lookup("请先填写 API Key")
        case let .httpStatus(code, detail):
            if let detail, !detail.isEmpty {
                ErrorLocalization.format("服务商返回 HTTP %@：%@", [String(describing: code), String(describing: detail)])
            } else {
                ErrorLocalization.format("服务商返回 HTTP %@", [String(describing: code)])
            }
        case .invalidResponse: ErrorLocalization.lookup("服务商返回了无法识别的数据")
        case .incompleteReply: ErrorLocalization.lookup("未能确认回复完整，内容可能有缺失。")
        case .emptyResponse: ErrorLocalization.lookup("服务商没有返回内容")
        case .incompleteToolCall: ErrorLocalization.lookup("服务商返回了不完整的工具参数，请重试。")
        case .invalidGeneratedImage: ErrorLocalization.lookup("服务商返回了图片，但图片数据格式无法读取")
        case .textOutputUnsupported: ErrorLocalization.lookup("所选模型仅支持图片输出，请选择文字模型")
        case .generatedImageSaveFailed: ErrorLocalization.lookup("已收到图片，但无法读取或保存；请重试")
        case .providerStreamError(let message): message
        case .imageRequestTimedOut(let imageCount):
            ErrorLocalization.format("图片请求等待超时（本轮实际发送了 %@ 张图片）。可以重试，或关闭“持续发送历史图片”后再发送。", [String(describing: imageCount)])
        }
    }
}

enum AIChatService {
    private static let openRouterMultiImageRequestTimeout: TimeInterval = 300

    private static func applyOpenRouterMultiImageRequestTimeout(
        provider: ProviderConfiguration,
        messages: [ChatRequestMessage],
        to request: inout URLRequest
    ) {
        let imageCount = messages.reduce(into: 0) { count, message in
            count += message.images.count
        }
        // Keep single-image OCR probes on the normal timeout. Otherwise OCR's
        // sequential per-image fallback could wait five minutes for every item.
        guard provider.isOpenRouter, imageCount > 1 else { return }
        request.timeoutInterval = max(
            request.timeoutInterval,
            openRouterMultiImageRequestTimeout
        )
    }

    private static func userFacingStreamError(
        _ error: Error,
        messages: [ChatRequestMessage]
    ) -> Error {
        let imageCount = messages.reduce(into: 0) { count, message in
            count += message.images.count
        }
        guard imageCount > 0,
              let urlError = error as? URLError,
              urlError.code == .timedOut else {
            return error
        }
        return AIChatServiceError.imageRequestTimedOut(imageCount)
    }

    static func streamReply(
        provider: ProviderConfiguration,
        modelID: String,
        messages: [ChatRequestMessage],
        options: ChatRequestOptions = ChatRequestOptions()
    ) -> AsyncThrowingStream<ChatStreamEvent, Error> {
        if usesDedicatedImageAPI(provider: provider, modelID: modelID) {
            if options.externalImageGeneration {
                return AsyncThrowingStream { $0.finish(throwing: OpenAIRequestPolicy.ConfigurationError(message: ErrorLocalization.lookup("请在助手设置中选择跟随聊天模型，或使用文字聊天模型调用指定生图模型。"))) }
            }
            return directImageReply(provider: provider, modelID: modelID, messages: messages, options: options)
        }
        return AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    guard !normalizedAPIKey(for: provider).isEmpty else {
                        throw AIChatServiceError.missingAPIKey
                    }

                    let stream: AsyncThrowingStream<ChatStreamEvent, Error>
                    switch provider.type {
                    case .openAI, .mistral:
                        if MistralRequestPolicy.usesConversations(provider: provider, modelID: modelID, options: options) {
                            stream = mistralConversationsStream(provider: provider, modelID: modelID, messages: messages, options: options)
                        } else {
                        stream = usesOpenAIResponses(provider: provider, modelID: modelID, builtInSearch: options.builtInSearch, builtInImageGeneration: options.builtInImageGeneration, hasFunctionTools: !(options.tools?.isEmpty ?? true))
                            ? openAIResponsesStream(provider: provider, modelID: modelID, messages: messages, options: options)
                            : (options.builtInSearch
                                ? openAIStreamWithTools(provider: provider, modelID: modelID, messages: messages, options: options)
                                : openAIStream(provider: provider, modelID: modelID, messages: messages, options: options))
                        }
                    case .claude:
                        stream = options.builtInSearch
                            ? claudeStreamWithTools(provider: provider, modelID: modelID, messages: messages, options: options)
                            : claudeStream(provider: provider, modelID: modelID, messages: messages, options: options)
                    case .google:
                        stream = options.builtInSearch
                            ? googleStreamWithTools(provider: provider, modelID: modelID, messages: messages, options: options)
                            : googleStream(provider: provider, modelID: modelID, messages: messages, options: options)
                    }

                    for try await chunk in stream {
                        try Task.checkCancellation()
                        continuation.yield(chunk)
                    }
                    continuation.finish()
                } catch is CancellationError {
                    continuation.finish()
                } catch {
                    continuation.finish(
                        throwing: userFacingStreamError(error, messages: messages)
                    )
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// 非流式地取一段完整回复（用于标题生成等）。
    static func generateText(
        provider: ProviderConfiguration,
        modelID: String,
        prompt: String,
        options: ChatRequestOptions = ChatRequestOptions()
    ) async throws -> String {
        // Titles and summaries must not create a paid image
        // that this text-only consumer would subsequently discard.
        guard !usesOpenRouterImageAPI(provider: provider, modelID: modelID) else {
            throw AIChatServiceError.textOutputUnsupported
        }
        var result = ""
        for try await event in streamReply(
            provider: provider,
            modelID: modelID,
            messages: [ChatRequestMessage(role: "user", content: prompt)],
            options: options
        ) {
            if case .text(let chunk) = event {
                result += chunk
            }
        }
        return result
    }

    /// Stream with tool call loop. When the model calls tools, executes the handler
    /// and continues the conversation until a final text response is produced.
    /// Maximum 10 rounds to prevent infinite loops.
    static func streamReplyWithTools(
        provider: ProviderConfiguration,
        modelID: String,
        messages: [ChatRequestMessage],
        options: ChatRequestOptions,
        toolHandler: @escaping ToolCallHandler
    ) -> AsyncThrowingStream<ChatStreamEvent, Error> {
        if usesDedicatedImageAPI(provider: provider, modelID: modelID) {
            if options.externalImageGeneration {
                return AsyncThrowingStream { $0.finish(throwing: OpenAIRequestPolicy.ConfigurationError(message: ErrorLocalization.lookup("请在助手设置中选择跟随聊天模型，或使用文字聊天模型调用指定生图模型。"))) }
            }
            return directImageReply(provider: provider, modelID: modelID, messages: messages, options: options)
        }
        return AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    guard !normalizedAPIKey(for: provider).isEmpty else {
                        throw AIChatServiceError.missingAPIKey
                    }

                    var conversationMessages = messages
                    var searches: NativeSearchSummary?
                    var roundCount = 0
                    let maxRounds = 10

                    while roundCount < maxRounds {
                        roundCount += 1
                        try Task.checkCancellation()
                        let roundOptions = options
                        let priorSearches = searches

                        let stream: AsyncThrowingStream<ChatStreamEvent, Error>
                        switch provider.type {
                        case .openAI, .mistral:
                            if MistralRequestPolicy.usesConversations(provider: provider, modelID: modelID, options: roundOptions) {
                                stream = mistralConversationsStream(provider: provider, modelID: modelID, messages: conversationMessages, options: roundOptions)
                            } else {
                            stream = usesOpenAIResponses(provider: provider, modelID: modelID, builtInSearch: options.builtInSearch, builtInImageGeneration: options.builtInImageGeneration, hasFunctionTools: !(options.tools?.isEmpty ?? true))
                                ? openAIResponsesStream(provider: provider, modelID: modelID, messages: conversationMessages, options: roundOptions)
                                : openAIStreamWithTools(provider: provider, modelID: modelID, messages: conversationMessages, options: roundOptions)
                            }
                        case .claude:
                            stream = claudeStreamWithTools(provider: provider, modelID: modelID, messages: conversationMessages, options: roundOptions)
                        case .google:
                            stream = googleStreamWithTools(provider: provider, modelID: modelID, messages: conversationMessages, options: roundOptions)
                        }

                        var accumulatedText = ""
                        var accumulatedReasoning = ""
                        var pendingToolCalls: [ToolCallInfo] = []

                        for try await event in stream {
                            try Task.checkCancellation()
                            switch event {
                            case .text(let chunk):
                                accumulatedText += chunk
                                continuation.yield(.text(chunk))
                            case .reasoning(let chunk):
                                accumulatedReasoning += chunk
                                continuation.yield(.reasoning(chunk))
                            case .nativeSearch(let update):
                                let summary = update.following(priorSearches)
                                searches = summary
                                continuation.yield(.nativeSearch(summary))
                            case .usage(let u):
                                continuation.yield(.usage(u))
                            case .toolCalls(let calls):
                                pendingToolCalls.append(contentsOf: calls)
                            case .toolResults:
                                break
                            case .generatedImage, .generatedFile, .imageGenerationProgress, .preparingTool:
                                continuation.yield(event)
                            }
                        }

                        if pendingToolCalls.isEmpty {
                            continuation.finish()
                            return
                        }

                        continuation.yield(.toolCalls(pendingToolCalls))

                        var toolResults: [ToolResultInfo] = []
                        for call in pendingToolCalls {
                            try Task.checkCancellation()
                            let result = await toolHandler(call.name, call.arguments, call.localFileBatch ?? call.id)
                            toolResults.append(ToolResultInfo(
                                id: call.id,
                                name: call.name,
                                arguments: call.arguments,
                                content: result
                            ))
                        }
                        continuation.yield(.toolResults(toolResults))

                        switch provider.type {
                        case .openAI, .mistral:
                            let reasoningDetails = pendingToolCalls.lazy.compactMap {
                                $0.metadata?["openrouter_reasoning_details"] as? [[String: Any]]
                            }.first
                            conversationMessages = appendOpenAIToolRound(
                                messages: conversationMessages,
                                assistantText: accumulatedText,
                                assistantReasoning: accumulatedReasoning,
                                assistantReasoningDetails: reasoningDetails,
                                toolCalls: pendingToolCalls,
                                toolResults: toolResults
                            )
                        case .claude:
                            conversationMessages = appendClaudeToolRound(
                                messages: conversationMessages,
                                assistantText: accumulatedText,
                                assistantReasoning: accumulatedReasoning,
                                toolCalls: pendingToolCalls,
                                toolResults: toolResults
                            )
                        case .google:
                            conversationMessages = appendGeminiToolRound(
                                messages: conversationMessages,
                                assistantText: accumulatedText,
                                toolCalls: pendingToolCalls,
                                toolResults: toolResults
                            )
                        }
                    }
                    continuation.finish()
                } catch is CancellationError {
                    continuation.finish()
                } catch {
                    continuation.finish(
                        throwing: userFacingStreamError(error, messages: messages)
                    )
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    // MARK: - Tool Round Message Builders

    private static func appendOpenAIToolRound(
        messages: [ChatRequestMessage],
        assistantText: String,
        assistantReasoning: String,
        assistantReasoningDetails: [[String: Any]]?,
        toolCalls: [ToolCallInfo],
        toolResults: [ToolResultInfo]
    ) -> [ChatRequestMessage] {
        var result = messages
        let toolCallsJSON: [[String: Any]] = toolCalls.map { call in
            var args = "{}"
            if let data = try? JSONSerialization.data(
                withJSONObject: call.arguments,
                options: [.sortedKeys]
            ),
               let str = String(data: data, encoding: .utf8) {
                args = str
            }
            return [
                "id": call.id,
                "type": "function",
                "function": ["name": call.name, "arguments": args]
            ] as [String: Any]
        }
        let assistantMsg = ChatRequestMessage(
            role: "assistant",
            content: assistantText,
            toolCallsJSON: toolCallsJSON,
            reasoning: assistantReasoning.isEmpty ? nil : assistantReasoning,
            reasoningDetailsJSON: assistantReasoningDetails,
            contentBlocks: toolCalls.lazy.compactMap { $0.metadata?["mistral_chat_content"] as? [[String: Any]] }.first,
            responseItems: toolCalls.lazy.compactMap {
                $0.metadata?["responses_output"] as? [[String: Any]]
            }.first,
            mistralEntries: toolCalls.lazy.compactMap { $0.metadata?["mistral_entries"] as? [[String: Any]] }.first
        )
        result.append(assistantMsg)
        for tr in toolResults {
            result.append(ChatRequestMessage(
                role: "tool",
                content: tr.content,
                toolCallID: tr.id
            ))
        }
        return result
    }

    private static func appendClaudeToolRound(
        messages: [ChatRequestMessage],
        assistantText: String,
        assistantReasoning: String,
        toolCalls: [ToolCallInfo],
        toolResults: [ToolResultInfo]
    ) -> [ChatRequestMessage] {
        var result = messages
        var blocks: [[String: Any]] = []
        if !assistantText.isEmpty {
            blocks.append(["type": "text", "text": assistantText])
        }
        for call in toolCalls {
            blocks.append([
                "type": "tool_use",
                "id": call.id,
                "name": call.name,
                "input": call.arguments
            ] as [String: Any])
        }
        let originalBlocks = toolCalls.lazy.compactMap {
            $0.metadata?["claude_content_blocks"] as? [[String: Any]]
        }.first
        result.append(ChatRequestMessage(role: "assistant", content: "", contentBlocks: originalBlocks ?? blocks))
        var toolResultBlocks: [[String: Any]] = []
        for tr in toolResults {
            toolResultBlocks.append([
                "type": "tool_result",
                "tool_use_id": tr.id,
                "content": tr.content
            ] as [String: Any])
        }
        result.append(ChatRequestMessage(role: "user", content: "", contentBlocks: toolResultBlocks))
        return result
    }

    private static func appendGeminiToolRound(
        messages: [ChatRequestMessage],
        assistantText: String,
        toolCalls: [ToolCallInfo],
        toolResults: [ToolResultInfo]
    ) -> [ChatRequestMessage] {
        var result = messages
        result.append(ChatRequestMessage(
            role: "assistant",
            content: assistantText,
            functionCalls: toolCalls.map { ($0.name, $0.arguments) },
            geminiParts: toolCalls.lazy.compactMap {
                $0.metadata?["gemini_parts"] as? [[String: Any]]
            }.first
        ))
        result.append(ChatRequestMessage(
            role: "tool",
            content: "",
            functionResponses: toolResults.map { ($0.name, $0.content) },
            geminiParts: toolResults.map { result in
                var response: [String: Any] = ["name": result.name]
                if let call = toolCalls.first(where: { $0.id == result.id }),
                   let providerID = call.metadata?["gemini_call_id"] as? String {
                    response["id"] = providerID
                }
                let parsed = result.content.data(using: .utf8).flatMap {
                    try? JSONSerialization.jsonObject(with: $0) as? [String: Any]
                }
                response["response"] = parsed ?? ["result": result.content]
                return ["functionResponse": response]
            }
        ))
        return result
    }

    static func fetchModels(for provider: ProviderConfiguration) async throws -> [ModelConfiguration] {
        let apiKey = normalizedAPIKey(for: provider)
        guard !apiKey.isEmpty else {
            throw AIChatServiceError.missingAPIKey
        }

        var request: URLRequest
        switch provider.type {
        case .openAI, .mistral:
            guard let baseModelsURL = endpoint(baseURL: provider.baseURL, path: "/models") else {
                throw AIChatServiceError.invalidURL
            }
            let url: URL
            if provider.isOpenRouter,
               var components = URLComponents(url: baseModelsURL, resolvingAgainstBaseURL: false) {
                components.queryItems = [URLQueryItem(name: "output_modalities", value: "all")]
                guard let expandedURL = components.url else { throw AIChatServiceError.invalidURL }
                url = expandedURL
            } else {
                url = baseModelsURL
            }
            request = URLRequest(url: url)
            request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        case .claude:
            guard let url = endpoint(baseURL: provider.baseURL, path: "/models") else {
                throw AIChatServiceError.invalidURL
            }
            request = URLRequest(url: url)
            request.setValue(apiKey, forHTTPHeaderField: "x-api-key")
            request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
        case .google:
            guard var components = URLComponents(
                url: endpoint(baseURL: provider.baseURL, path: "/models") ?? URL(fileURLWithPath: "/"),
                resolvingAgainstBaseURL: false
            ) else {
                throw AIChatServiceError.invalidURL
            }
            components.queryItems = [URLQueryItem(name: "key", value: apiKey)]
            guard let url = components.url else { throw AIChatServiceError.invalidURL }
            request = URLRequest(url: url)
        }

        applyCustomHeaders(provider, to: &request)
        let (data, response) = try await makeSession(for: provider).data(for: request)
        try validate(response, body: data)
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw AIChatServiceError.invalidResponse
        }

        let models: [ModelConfiguration]
        switch provider.type {
        case .openAI, .mistral:
            let entries = object["data"] as? [[String: Any]] ?? []
            models = entries.compactMap { entry in
                guard let id = entry["id"] as? String, !id.isEmpty else { return nil }
                if provider.isOpenRouter || entry["supported_parameters"] is [String] {
                    return catalogModelConfiguration(entry: entry, id: id)
                }
                if MistralRequestPolicy.supportsNativeAPI(provider),
                   let capabilities = entry["capabilities"] as? [String: Any] {
                    let kind: ModelKind = capabilities["embedding"] as? Bool == true ? .embedding : .chat
                    // The official catalog also includes OCR, moderation and
                    // audio-only endpoints that cannot receive chat requests.
                    if kind == .chat, capabilities["completion_chat"] as? Bool == false { return nil }
                    var input: [ModelModality] = [.text]
                    if capabilities["vision"] as? Bool == true { input.append(.image) }
                    var abilities: [ModelAbility] = []
                    if kind == .chat {
                        if capabilities["function_calling"] as? Bool == true { abilities.append(.tool) }
                        if capabilities["reasoning"] as? Bool == true { abilities.append(.reasoning) }
                    }
                    return ModelConfiguration(id: id,
                        displayName: (entry["name"] as? String) ?? (entry["display_name"] as? String),
                        capabilityOverride: ModelCapabilities(kind: kind, input: input, output: [.text], abilities: abilities))
                }
                return ModelConfiguration(id: id, displayName: entry["display_name"] as? String)
            }
        case .claude:
            let entries = object["data"] as? [[String: Any]] ?? []
            models = entries.compactMap { entry in
                guard let id = entry["id"] as? String, !id.isEmpty else { return nil }
                return ModelConfiguration(id: id, displayName: entry["display_name"] as? String)
            }
        case .google:
            let entries = object["models"] as? [[String: Any]] ?? []
            models = entries.compactMap { entry in
                let methods = entry["supportedGenerationMethods"] as? [String] ?? []
                guard methods.contains("generateContent"),
                      let rawName = entry["name"] as? String else { return nil }
                let id = rawName.replacingOccurrences(of: "models/", with: "")
                return ModelConfiguration(id: id, displayName: entry["displayName"] as? String)
            }
        }

        return models.sorted {
            $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending
        }
    }

    static func fetchBalance(for provider: ProviderConfiguration) async throws -> ProviderBalanceResult {
        let apiKey = normalizedAPIKey(for: provider)
        guard !apiKey.isEmpty else {
            throw AIChatServiceError.missingAPIKey
        }
        let path = provider.balanceAPIPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = endpoint(
            baseURL: provider.baseURL,
            path: path.isEmpty ? "/credits" : path
        ) else {
            throw AIChatServiceError.invalidURL
        }

        var request = URLRequest(url: url)
        switch provider.type {
        case .openAI, .mistral:
            request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        case .claude:
            request.setValue(apiKey, forHTTPHeaderField: "x-api-key")
            request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
        case .google:
            guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
                throw AIChatServiceError.invalidURL
            }
            var items = components.queryItems ?? []
            items.removeAll { $0.name == "key" }
            items.append(URLQueryItem(name: "key", value: apiKey))
            components.queryItems = items
            guard let keyedURL = components.url else { throw AIChatServiceError.invalidURL }
            request.url = keyedURL
        }
        applyCustomHeaders(provider, to: &request)

        let (data, response) = try await makeSession(for: provider).data(for: request)
        try validate(response, body: data)
        let object = try JSONSerialization.jsonObject(with: data)

        if provider.isOpenRouter,
           let root = object as? [String: Any],
           let creditData = root["data"] as? [String: Any],
           let total = numericValue(creditData["total_credits"]),
           let used = numericValue(creditData["total_usage"]) {
            return .credits(remaining: formatDecimal(max(0, total - used)), total: formatDecimal(total))
        }

        let resultPath = provider.balanceResultPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !resultPath.isEmpty,
              let value = jsonValue(at: resultPath, in: object) else {
            throw AIChatServiceError.invalidResponse
        }
        if let number = numericValue(value) {
            return .value(formatDecimal(number))
        }
        if let string = value as? String, !string.isEmpty {
            return .value(string)
        }
        throw AIChatServiceError.invalidResponse
    }

    private static func catalogModelConfiguration(
        entry: [String: Any],
        id: String
    ) -> ModelConfiguration {
        let architecture = entry["architecture"] as? [String: Any] ?? [:]
        let rawInput = architecture["input_modalities"] as? [String] ?? []
        let rawOutput = architecture["output_modalities"] as? [String] ?? []
        let parameters = Set(entry["supported_parameters"] as? [String] ?? [])

        let input = ModelModality.allCases.filter { rawInput.contains($0.rawValue) }
        let output = ModelModality.allCases.filter { rawOutput.contains($0.rawValue) }
        let kind: ModelKind = rawOutput.contains("embeddings")
            || ModelCapabilityRegistry.isLikelyEmbeddingID(id)
            ? .embedding
            : .chat

        var abilities: [ModelAbility] = []
        if parameters.contains("tools") || parameters.contains("tool_choice") {
            abilities.append(.tool)
        }
        if parameters.contains("reasoning")
            || parameters.contains("include_reasoning")
            || parameters.contains("reasoning_effort") {
            abilities.append(.reasoning)
        }

        let metadata = ModelCapabilities(
            kind: kind,
            input: input.isEmpty ? [.text] : input,
            output: output.isEmpty ? [.text] : output,
            abilities: abilities
        )
        return ModelConfiguration(
            id: id,
            displayName: (entry["name"] as? String) ?? (entry["display_name"] as? String),
            capabilityOverride: {
                var inferred = ModelCapabilityRegistry.infer(id: id, base: metadata)
                if entry["supported_parameters"] is [String] {
                    inferred.abilities = kind == .embedding ? [] : abilities
                }
                return inferred
            }(),
            supportedEndpoints: entry["endpoints"] as? [String]
        )
    }

    static func usesOpenRouterImageAPI(provider: ProviderConfiguration, modelID: String) -> Bool {
        guard provider.type == .openAI, provider.isOpenRouter else { return false }
        let model = provider.models.first(where: { $0.id == modelID }) ?? ModelConfiguration(id: modelID)
        if let endpoints = model.supportedEndpoints, !endpoints.isEmpty {
            return endpoints.contains { $0.hasSuffix("/images") }
                && !endpoints.contains { $0.hasSuffix("/chat/completions") }
        }
        // Existing installations have no endpoint metadata. GPT Image models
        // require Images even when an old capability record says text+image.
        // GPT-5 Image and Gemini image chat models must retain their chat route.
        let name = modelID.lowercased().split(separator: "/").last ?? ""
        return name.hasPrefix("gpt-image-")
            || (model.capabilities.output.contains(.image) && !model.capabilities.output.contains(.text))
    }

    static func usesDedicatedImageAPI(provider: ProviderConfiguration, modelID: String) -> Bool {
        if usesOpenRouterImageAPI(provider: provider, modelID: modelID) { return true }
        guard provider.supportsExternalImageGeneration else { return false }
        let model = provider.models.first { $0.id == modelID } ?? ModelConfiguration(id: modelID)
        guard model.capabilities.output.contains(.image) else { return false }
        // OpenRouter conversational image models keep their existing chat route.
        return !provider.isOpenRouter
    }

    /// Reuses the same generator, reference encoding and cancellation as an
    /// explicitly selected image model; image-only models need no chat planner.
    static func directImageReply(
        provider: ProviderConfiguration, modelID: String,
        messages: [ChatRequestMessage], options: ChatRequestOptions
    ) -> AsyncThrowingStream<ChatStreamEvent, Error> {
        if usesOpenRouterImageAPI(provider: provider, modelID: modelID) {
            return openRouterImageStream(provider: provider, modelID: modelID, messages: messages, options: options)
        }
        return AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    try Task.checkCancellation()
                    continuation.yield(.imageGenerationProgress("正在生成图片"))
                    var seen = Set<String>()
                    let references = messages.flatMap { $0.imageGenerationReferences.isEmpty ? $0.images : $0.imageGenerationReferences }.map {
                        ImageGenerationReference(mimeType: $0.mimeType, base64Data: $0.base64Data)
                    }.filter { seen.insert($0.id).inserted }
                    let images = try await ExternalImageGenerationService.generate(
                        provider: provider, modelID: modelID,
                        prompt: imageGenerationPrompt(messages: messages, systemPrompt: options.systemPrompt),
                        references: references
                    )
                    for image in images {
                        try Task.checkCancellation()
                        continuation.yield(.generatedImage(image.data, mimeType: image.mimeType))
                    }
                    continuation.finish()
                } catch is CancellationError { continuation.finish() }
                catch { continuation.finish(throwing: userFacingStreamError(error, messages: messages)) }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    private static func openRouterImageStream(
        provider: ProviderConfiguration,
        modelID: String,
        messages: [ChatRequestMessage],
        options: ChatRequestOptions
    ) -> AsyncThrowingStream<ChatStreamEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    let key = normalizedAPIKey(for: provider)
                    guard !key.isEmpty else { throw AIChatServiceError.missingAPIKey }
                    guard let url = endpoint(baseURL: provider.baseURL, path: "/images") else {
                        throw AIChatServiceError.invalidURL
                    }
                    var request = URLRequest(url: url)
                    request.httpMethod = "POST"
                    request.timeoutInterval = 300
                    request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
                    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                    request.setValue("application/json", forHTTPHeaderField: "Accept")
                    applyCustomHeaders(provider, modelID: modelID, to: &request)

                    var body: [String: Any] = [
                        "model": modelID,
                        "prompt": imageGenerationPrompt(messages: messages, systemPrompt: options.systemPrompt)
                    ]
                    // These images have already passed the conversation's history
                    // and attachment-selection rules. Preserve them for image edits.
                    var references: [[String: Any]] = []
                    var seenReferences = Set<String>()
                    for image in messages.flatMap({ $0.imageGenerationReferences.isEmpty ? $0.images : $0.imageGenerationReferences }) {
                        let value = "data:\(image.mimeType);base64,\(image.base64Data)"
                        if seenReferences.insert(value).inserted {
                            references.append(["type": "image_url", "image_url": ["url": value]])
                        }
                    }
                    if !references.isEmpty { body["input_references"] = references }
                    mergeCustomBody(provider, modelID: modelID, into: &body)
                    // Provider-level chat defaults are not Images API fields.
                    // Keep image settings and provider routing, including model overrides.
                    for field in ["messages", "input", "modalities", "stream_options", "tools", "tool_choice",
                                  "parallel_tool_calls", "temperature", "top_p", "max_tokens", "max_completion_tokens",
                                  "reasoning", "thinking", "plugins", "response_format", "service_tier"] {
                        body.removeValue(forKey: field)
                    }
                    body["stream"] = false
                    request.httpBody = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
                    try Task.checkCancellation()
                    continuation.yield(.imageGenerationProgress("正在生成图片"))
                    let (data, response) = try await makeSession(for: provider).data(for: request)
                    try Task.checkCancellation()
                    try validate(response, body: data)
                    guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                        throw AIChatServiceError.invalidResponse
                    }
                    if let error = object["error"] as? [String: Any] {
                        throw AIChatServiceError.providerStreamError(error["message"] as? String
                            ?? ErrorLocalization.lookup("服务商中断了回复"))
                    }
                    guard let rows = object["data"] as? [[String: Any]], !rows.isEmpty else {
                        throw AIChatServiceError.emptyResponse
                    }
                    for row in rows {
                        try Task.checkCancellation()
                        guard let encoded = row["b64_json"] as? String,
                              let image = Data(base64Encoded: encoded), !image.isEmpty else {
                            throw AIChatServiceError.invalidGeneratedImage
                        }
                        let mime = row["media_type"] as? String ?? "image/png"
                        continuation.yield(.generatedImage(image, mimeType: mime))
                    }
                    if let usage = object["usage"] as? [String: Any] {
                        continuation.yield(.usage(StreamUsage(
                            promptTokens: integerValue(usage["prompt_tokens"]),
                            completionTokens: integerValue(usage["completion_tokens"]),
                            cachedTokens: cachedPromptTokens(in: usage),
                            cacheWriteTokens: cacheWriteTokens(in: usage),
                            cacheWrite30mTokens: cacheWriteTokens(in: usage, lifetime: "ttl_30m_tokens"),
                            cacheWrite12hTokens: cacheWriteTokens(in: usage, lifetime: "ttl_12h_tokens"),
                            totalTokens: integerValue(usage["total_tokens"])
                        )))
                    }
                    continuation.finish()
                } catch is CancellationError {
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: userFacingStreamError(error, messages: messages))
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    private static func imageGenerationPrompt(messages: [ChatRequestMessage], systemPrompt: String?) -> String {
        var parts: [String] = []
        if let instructions = systemPrompt?.trimmingCharacters(in: .whitespacesAndNewlines), !instructions.isEmpty {
            parts.append("Instructions:\n\(instructions)")
        }
        let context = messages.filter {
            ["system", "user", "assistant"].contains($0.role)
                && !$0.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        if parts.isEmpty, context.count == 1, let message = context.first, message.role == "user" {
            return message.content
        }
        parts.append(contentsOf: context.map { "\($0.role):\n\($0.content)" })
        return parts.joined(separator: "\n\n")
    }

    private static func usesOpenAIResponses(
        provider: ProviderConfiguration,
        modelID: String,
        builtInSearch: Bool = false,
        builtInImageGeneration: Bool = false,
        hasFunctionTools: Bool = false
    ) -> Bool {
        guard provider.type == .openAI else { return false }
        if provider.useResponsesAPI { return true }
        if provider.isOfficialOpenAI, OpenAIRequestPolicy.requiresResponses(modelID) { return true }
        if provider.isOfficialOpenAI, hasFunctionTools, OpenAIRequestPolicy.prefersResponsesForTools(modelID) { return true }
        if builtInSearch || builtInImageGeneration, !provider.isOpenRouter,
           URL(string: provider.baseURL)?.host?.lowercased() == "api.openai.com" { return true }
        guard
              let host = URL(string: provider.baseURL)?.host?.lowercased(),
              host == "api.openai.com",
              let model = provider.models.first(where: { $0.id == modelID }) else {
            return false
        }
        return model.builtInTools.contains { $0 != .imageGeneration }
    }

    private static func toolArguments(_ json: String) throws -> [String: Any] {
        guard let object = try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any] else {
            throw AIChatServiceError.incompleteToolCall
        }
        return object
    }

    private static func openAIResponsesStream(
        provider: ProviderConfiguration,
        modelID: String,
        messages: [ChatRequestMessage],
        options: ChatRequestOptions
    ) -> AsyncThrowingStream<ChatStreamEvent, Error> {
        return AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    let apiKey = normalizedAPIKey(for: provider)
                    guard let url = endpoint(baseURL: provider.baseURL, path: "/responses") else {
                        throw AIChatServiceError.invalidURL
                    }

                    var request = options.makeStreamRequest(url: url)
                    request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")

                    var body: [String: Any] = [
                        "model": modelID,
                        "input": openAIResponsesInput(messages),
                        "stream": true
                    ]
                    if let instructions = options.systemPrompt?.trimmingCharacters(in: .whitespacesAndNewlines),
                       !instructions.isEmpty {
                        body["instructions"] = instructions
                    }
                    if let maxTokens = options.maxTokens {
                        body["max_output_tokens"] = maxTokens
                    }
                    if let temperature = options.temperature { body["temperature"] = temperature }
                    if let topP = options.topP { body["top_p"] = topP }

                    let builtIns = (provider.models.first(where: { $0.id == modelID })?.builtInTools ?? [])
                        .filter { $0 != .imageGeneration }
                    let responseTools = openAIResponsesTools(builtIns: builtIns, functionTools: options.tools)
                    if !responseTools.isEmpty {
                        body["tools"] = responseTools
                    }

                    applyCustomHeaders(provider, modelID: modelID, to: &request)
                    applyClaudePromptCaching(provider, modelID: modelID, into: &body)
                    mergeCustomBody(provider, modelID: modelID, into: &body)
                    try applyBuiltInSearch(provider, modelID: modelID, enabled: options.builtInSearch, into: &body)
                    applyOpenRouterReasoning(
                        provider,
                        thinkingBudget: options.thinkingBudget,
                        usesResponsesAPI: true,
                        into: &body
                    )
                    applyOpenRouterSession(provider, sessionID: options.sessionID, into: &body)
                    try applyOfficialOpenAI(provider, modelID: modelID, options: options, responses: true, body: &body, request: &request)
                    applyOpenRouterMultiImageRequestTimeout(
                        provider: provider,
                        messages: messages,
                        to: &request
                    )
                    request.httpBody = try JSONSerialization.data(
                        withJSONObject: body,
                        options: [.sortedKeys]
                    )

                    let (bytes, response) = try await makeSession(for: provider).bytes(for: request)
                    try await validateStreamingResponse(response, bytes: bytes)

                    var pendingFunctionIDs = Set<String>()
                    var responseCompleted = false
                    var responseID: String?
                    var receivedText = Data()
                    var completedOutput: [[String: Any]] = []
                    var outputByIndex: [Int: [String: Any]] = [:]
                    var emittedImageKeys = Set<String>()

                    func imageEvent(
                        from item: [String: Any],
                        emittedKeys: inout Set<String>
                    ) throws -> ChatStreamEvent? {
                        guard item["type"] as? String == "image_generation_call" else { return nil }
                        guard let encoded = item["result"] as? String,
                              let data = Data(base64Encoded: encoded), !data.isEmpty else {
                            throw AIChatServiceError.invalidGeneratedImage
                        }
                        let key = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
                        guard emittedKeys.insert(key).inserted else { return nil }
                        let format = (item["output_format"] as? String) ?? "png"
                        return .generatedImage(data, mimeType: "image/\(format == "jpg" ? "jpeg" : format)")
                    }

                    var search = NativeSearchObserver()

                    var events = ChatEventReader(bytes)
                    defer { events.close() }
                    while !responseCompleted, let object = try await events.next() {
                        guard let type = object["type"] as? String else { continue }

                        if type == "response.output_text.delta" {
                            if let delta = object["delta"] as? String, !delta.isEmpty {
                                receivedText.append(contentsOf: delta.utf8)
                                continuation.yield(.text(delta))
                            }
                            continue
                        }
                        if let update = search.responses(object) {
                            continuation.yield(.nativeSearch(update))
                        }
                        switch type {
                        case "response.created":
                            responseID = (object["response"] as? [String: Any])?["id"] as? String
                        case "response.failed", "response.error", "response.cancelled":
                            throw streamError(object["response"] as? [String: Any] ?? object)
                        case "response.reasoning.delta",
                             "response.reasoning_summary_text.delta",
                             "response.reasoning_text.delta":
                            if let delta = object["delta"] as? String, !delta.isEmpty {
                                let event = ChatStreamEvent.reasoning(delta)
                                continuation.yield(event)
                            }
                        case "response.image_generation_call.in_progress", "response.image_generation_call.generating":
                            continuation.yield(.imageGenerationProgress("正在生成图片"))
                        case "response.output_item.added":
                            guard let item = object["item"] as? [String: Any] else { break }
                            if item["type"] as? String == "image_generation_call" {
                                continuation.yield(.imageGenerationProgress("正在生成图片"))
                                break
                            }
                            guard item["type"] as? String == "function_call" else { break }
                            if let name = item["name"] as? String, !name.isEmpty {
                                continuation.yield(.preparingTool(object["output_index"] as? Int ?? 0, name))
                            }
                            pendingFunctionIDs.insert(item["id"] as? String ?? String(object["output_index"] as? Int ?? 0))
                        case "response.function_call_arguments.delta":
                            pendingFunctionIDs.insert(object["item_id"] as? String ?? String(object["output_index"] as? Int ?? 0))
                        case "response.output_item.done":
                            guard let item = object["item"] as? [String: Any] else { break }
                            outputByIndex[object["output_index"] as? Int ?? outputByIndex.count] = item
                            if item["type"] as? String == "function_call" {
                                pendingFunctionIDs.insert(item["id"] as? String ?? String(object["output_index"] as? Int ?? 0))
                            } else if let event = try imageEvent(
                                from: item,
                                emittedKeys: &emittedImageKeys
                            ) {
                                continuation.yield(event)
                            }
                        case "response.completed", "response.incomplete":
                            let responseObject = object["response"] as? [String: Any] ?? object
                            if let responseID, let id = responseObject["id"] as? String, id != responseID {
                                throw AIChatServiceError.incompleteReply
                            }
                            if let usage = responseObject["usage"] as? [String: Any] {
                                let event = ChatStreamEvent.usage(StreamUsage(
                                    promptTokens: integerValue(usage["input_tokens"]),
                                    completionTokens: integerValue(usage["output_tokens"]),
                                    cachedTokens: cachedPromptTokens(in: usage),
                                    cacheWriteTokens: cacheWriteTokens(in: usage),
                                    cacheWrite30mTokens: cacheWriteTokens(in: usage, lifetime: "ttl_30m_tokens"),
                                    cacheWrite12hTokens: cacheWriteTokens(in: usage, lifetime: "ttl_12h_tokens"),
                                    totalTokens: integerValue(usage["total_tokens"])
                                ))
                                continuation.yield(event)
                            }
                            let output = responseObject["output"] as? [[String: Any]] ?? []
                            if responseObject["error"] is [String: Any] { throw streamError(responseObject) }
                            let status = responseObject["status"] as? String
                            guard type == "response.completed", status == nil || status == "completed" else {
                                if options.requireCompleteSummary { throw truncatedSummaryError() }
                                if !pendingFunctionIDs.isEmpty || output.contains(where: { $0["type"] as? String == "function_call" }) {
                                    throw AIChatServiceError.incompleteToolCall
                                }
                                throw AIChatServiceError.incompleteReply
                            }
                            try reconcileResponseText(output, received: receivedText, into: continuation)
                            completedOutput = output
                            for (index, item) in output.enumerated() {
                                if item["type"] as? String == "function_call" {
                                    pendingFunctionIDs.insert(item["id"] as? String ?? String(index))
                                } else if let event = try imageEvent(
                                    from: item,
                                    emittedKeys: &emittedImageKeys
                                ) {
                                    continuation.yield(event)
                                }
                            }
                            responseCompleted = true
                        default:
                            break
                        }
                    }

                    try Task.checkCancellation()
                    if !responseCompleted {
                        if options.requireCompleteSummary { throw truncatedSummaryError() }
                        if !pendingFunctionIDs.isEmpty { throw AIChatServiceError.incompleteToolCall }
                        // Only response.completed certifies an official Responses reply.
                        // Gateways can instead use [DONE] or a clean end of the HTTP body.
                        if provider.isOfficialOpenAI { throw AIChatServiceError.incompleteReply }
                        try events.validate(provider)
                    }
                    let replayOutput = completedOutput.isEmpty
                        ? outputByIndex.sorted { $0.key < $1.key }.map(\.value)
                        : completedOutput
                    // Calls may depend on earlier calls in the same response.
                    // Dictionary/ID order is not the model's output order.
                    let outputCalls = replayOutput.filter { $0["type"] as? String == "function_call" }
                    let completedIDs = Set(replayOutput.enumerated().compactMap { index, item -> String? in
                        guard item["type"] as? String == "function_call" else { return nil }
                        return item["id"] as? String ?? String(index)
                    })
                    let calls: [ToolCallInfo] = try outputCalls.map { item in
                        guard responseCompleted, (item["status"] as? String ?? "completed") == "completed",
                              let id = item["call_id"] as? String, !id.isEmpty,
                              let name = item["name"] as? String, !name.isEmpty,
                              let json = item["arguments"] as? String else { throw AIChatServiceError.incompleteToolCall }
                        return ToolCallInfo(id: id, name: name, arguments: try toolArguments(json),
                                            metadata: ["responses_output": replayOutput])
                    }
                    guard Set(calls.map(\.id)).count == calls.count,
                          pendingFunctionIDs.isSubset(of: completedIDs) else {
                        throw AIChatServiceError.incompleteToolCall
                    }
                    if !calls.isEmpty {
                        let event = ChatStreamEvent.toolCalls(calls)
                        continuation.yield(event)
                    }
                    continuation.finish()
                } catch is CancellationError {
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    // Only a completed assistant text snapshot can fill a missing suffix. Never
    // promote reasoning, tool arguments or an item-level "done" to an answer.
    private static func reconcileResponseText(
        _ output: [[String: Any]], received: Data,
        into stream: AsyncThrowingStream<ChatStreamEvent, Error>.Continuation
    ) throws {
        var text = ""
        for item in output where item["type"] as? String == "message" && item["role"] as? String == "assistant" {
            // Only ordinary answer text has a one-to-one match with the displayed stream.
            if let phase = item["phase"] as? String, phase != "final_answer" { return }
            guard (item["status"] as? String ?? "completed") == "completed" else {
                throw AIChatServiceError.incompleteReply
            }
            for part in item["content"] as? [[String: Any]] ?? [] where part["type"] as? String == "output_text" {
                if let value = part["text"] as? String { text.append(value) }
            }
        }
        guard !text.isEmpty else { return }
        let snapshot = Data(text.utf8)
        if snapshot == received { return }
        guard snapshot.count > received.count && snapshot.prefix(received.count) == received else {
            if text == String(decoding: received, as: UTF8.self) { return }
            throw AIChatServiceError.incompleteReply
        }
        stream.yield(.text(String(decoding: snapshot.dropFirst(received.count), as: UTF8.self)))
    }

    private static func openAIResponsesInput(_ messages: [ChatRequestMessage]) -> [[String: Any]] {
        var input: [[String: Any]] = []
        for message in messages {
            if let items = message.responseItems, !items.isEmpty {
                input.append(contentsOf: items)
                continue
            }
            if message.role == "tool", let callID = message.toolCallID {
                input.append([
                    "type": "function_call_output",
                    "call_id": callID,
                    "output": message.content
                ])
                continue
            }

            if message.role == "assistant", let calls = message.toolCallsJSON, !calls.isEmpty {
                if !message.content.isEmpty {
                    input.append(["role": "assistant", "content": message.content])
                }
                for call in calls {
                    let function = call["function"] as? [String: Any] ?? [:]
                    input.append([
                        "type": "function_call",
                        "call_id": (call["id"] as? String) ?? "call_\(UUID().uuidString)",
                        "name": (function["name"] as? String) ?? "",
                        "arguments": (function["arguments"] as? String) ?? "{}"
                    ])
                }
                continue
            }

            let role: String
            switch message.role {
            case "system": role = "developer"
            case "assistant": role = "assistant"
            default: role = "user"
            }
            guard !message.images.isEmpty else {
                input.append(["role": role, "content": message.content])
                continue
            }
            // Responses assistant content only accepts output_text/refusal. Keep
            // the assistant's text in its original role, then supply its images
            // as explicitly labelled reference data in an input message.
            // Image selection/limits have already been applied by AppModel.
            if role == "assistant", !message.content.isEmpty {
                input.append(["role": "assistant", "content": message.content])
            }
            var content: [[String: Any]] = []
            if role == "assistant" {
                content.append(["type": "input_text", "text": "Reference images from the preceding assistant reply. These are conversation context, not a new user request."])
            } else if !message.content.isEmpty {
                content.append(["type": "input_text", "text": message.content])
            }
            for image in message.images {
                content.append([
                    "type": "input_image",
                    "image_url": "data:\(image.mimeType);base64,\(image.base64Data)"
                ])
            }
            input.append(["role": role == "assistant" ? "user" : role, "content": content])
        }
        return input
    }

    private static func openAIResponsesTools(
        builtIns: [ModelBuiltInTool],
        functionTools: [[String: Any]]?
    ) -> [[String: Any]] {
        var result: [[String: Any]] = builtIns.map { tool in
            switch tool {
            case .codeInterpreter:
                return [
                    "type": "code_interpreter",
                    "container": ["type": "auto", "memory_limit": "4g"]
                ]
            case .imageGeneration:
                return ["type": "image_generation"]
            }
        }
        for tool in functionTools ?? [] {
            guard tool["type"] as? String == "function",
                  let function = tool["function"] as? [String: Any],
                  let name = function["name"] as? String,
                  !name.isEmpty else { continue }
            var converted: [String: Any] = ["type": "function", "name": name]
            if let description = function["description"] {
                converted["description"] = description
            }
            converted["parameters"] = function["parameters"] ?? ["type": "object", "properties": [:]]
            result.append(converted)
        }
        return result
    }

    private static func expectsOpenRouterImages(_ provider: ProviderConfiguration, modelID: String) -> Bool {
        provider.isOpenRouter && (provider.models.first(where: { $0.id == modelID })
            ?? ModelConfiguration(id: modelID)).capabilities.output.contains(.image)
    }

    private static func applyOpenRouterImageOutput(
        _ provider: ProviderConfiguration,
        modelID: String,
        body: inout [String: Any],
        request: inout URLRequest
    ) {
        guard expectsOpenRouterImages(provider, modelID: modelID) else { return }
        if body["modalities"] == nil {
            let capabilities = (provider.models.first(where: { $0.id == modelID })
                ?? ModelConfiguration(id: modelID)).capabilities
            body["modalities"] = capabilities.output.contains(.text) ? ["text", "image"] : ["image"]
        }
        request.timeoutInterval = max(request.timeoutInterval, 300)
    }

    private static func openAIStream(
        provider: ProviderConfiguration,
        modelID: String,
        messages: [ChatRequestMessage],
        options: ChatRequestOptions
    ) -> AsyncThrowingStream<ChatStreamEvent, Error> {
        sseStream(
            provider: provider,
            requireCompleteSummary: options.requireCompleteSummary,
            receivesChatImages: true,
            request: tryResult {
                let apiKey = normalizedAPIKey(for: provider)
                let path = provider.chatPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    ? "/chat/completions"
                    : provider.chatPath
                guard let url = endpoint(baseURL: provider.baseURL, path: path) else {
                    throw AIChatServiceError.invalidURL
                }
                var request = options.makeStreamRequest(url: url)
                request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
                var wireMessages = openAIChatMessages(messages, provider: provider, modelID: modelID)
                if let systemPrompt = options.systemPrompt {
                    wireMessages.insert(["role": "system", "content": systemPrompt], at: 0)
                }
                var body: [String: Any] = [
                    "model": modelID,
                    "messages": wireMessages,
                    "stream": true
                ]
                // OpenRouter 的部分上游不接受 stream_options；其余 OpenAI 兼容接口保留 usage 统计。
                if !provider.isOpenRouter && !MistralRequestPolicy.usesNativeChat(provider) {
                    body["stream_options"] = ["include_usage": true]
                }
                if let temperature = options.temperature {
                    body["temperature"] = temperature
                }
                if let topP = options.topP {
                    body["top_p"] = topP
                }
                if let maxTokens = options.maxTokens {
                    body["max_tokens"] = maxTokens
                }
                applyCustomHeaders(provider, modelID: modelID, to: &request)
                applyClaudePromptCaching(provider, modelID: modelID, into: &body)
                mergeCustomBody(provider, modelID: modelID, into: &body)
                applyOpenRouterImageOutput(provider, modelID: modelID, body: &body, request: &request)
                applyOpenRouterReasoning(
                    provider,
                    thinkingBudget: options.thinkingBudget,
                    usesResponsesAPI: false,
                    into: &body
                )
                applyOpenRouterSession(provider, sessionID: options.sessionID, into: &body)
                try applyOfficialOpenAI(provider, modelID: modelID, options: options, responses: false, body: &body, request: &request)
                applyOpenRouterMultiImageRequestTimeout(
                    provider: provider,
                    messages: messages,
                    to: &request
                )
                request.httpBody = try JSONSerialization.data(
                    withJSONObject: body,
                    options: [.sortedKeys]
                )
                return request
            },
            parse: { object, reader in
                var events: [ChatStreamEvent] = []
                // usage 那一段的 choices 通常为空，先单独处理。
                if let usage = object["usage"] as? [String: Any] {
                    events.append(.usage(StreamUsage(
                        promptTokens: integerValue(usage["prompt_tokens"]),
                        completionTokens: integerValue(usage["completion_tokens"]),
                        cachedTokens: cachedPromptTokens(in: usage),
                        cacheWriteTokens: cacheWriteTokens(in: usage),
                        cacheWrite30mTokens: cacheWriteTokens(in: usage, lifetime: "ttl_30m_tokens"),
                        cacheWrite12hTokens: cacheWriteTokens(in: usage, lifetime: "ttl_12h_tokens"),
                        totalTokens: integerValue(usage["total_tokens"])
                    )))
                }
                let choices = object["choices"] as? [[String: Any]]
                reader.noteStop(choices?.first?["finish_reason"] as? String)
                if let delta = choices?.first?["delta"] as? [String: Any]
                    ?? choices?.first?["message"] as? [String: Any] {
                    events += chatCompletionContentEvents(in: delta)
                }
                return events
            }
        )
    }

    private static func streamError(_ object: [String: Any]) -> AIChatServiceError {
        let error = object["error"] as? [String: Any] ?? object
        if let message = error["message"] as? String ?? object["error"] as? String,
           !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return .providerStreamError(message)
        }
        return .providerStreamError(ErrorLocalization.lookup("服务商中断了回复"))
    }

    private static func claudeStream(
        provider: ProviderConfiguration,
        modelID: String,
        messages: [ChatRequestMessage],
        options: ChatRequestOptions
    ) -> AsyncThrowingStream<ChatStreamEvent, Error> {
        sseStream(
            provider: provider,
            requireCompleteSummary: options.requireCompleteSummary,
            request: tryResult {
                let apiKey = normalizedAPIKey(for: provider)
                guard let url = endpoint(baseURL: provider.baseURL, path: "/messages") else {
                    throw AIChatServiceError.invalidURL
                }
                var request = options.makeStreamRequest(url: url)
                request.setValue(apiKey, forHTTPHeaderField: "x-api-key")
                request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
                let thinkingBudget = options.thinkingBudget ?? 0
                let thinkingEnabled = thinkingBudget != 0
                // Claude 需要明确的 budget_tokens；“自动”(-1) 时用一个合理默认。
                let (claudeBudget, maxTokens) = options.claudeTokenLimits
                var body: [String: Any] = [
                    "model": modelID,
                    "messages": claudeMessages(messages),
                    "max_tokens": maxTokens,
                    "stream": true
                ]
                if let systemPrompt = options.systemPrompt {
                    body["system"] = systemPrompt
                }
                if thinkingEnabled {
                    // 开启 thinking 时 Claude 不允许自定义 temperature/top_p。
                    body["thinking"] = ["type": "enabled", "budget_tokens": claudeBudget]
                } else {
                    if let temperature = options.temperature {
                        body["temperature"] = temperature
                    }
                    if let topP = options.topP {
                        body["top_p"] = topP
                    }
                }
                applyCustomHeaders(provider, modelID: modelID, to: &request)
                applyClaudePromptCaching(provider, modelID: modelID, into: &body)
                mergeCustomBody(provider, modelID: modelID, into: &body)
                request.httpBody = try JSONSerialization.data(
                    withJSONObject: body,
                    options: [.sortedKeys]
                )
                return request
            },
            parse: { object, reader in
                switch object["type"] as? String {
                case "message_start":
                    if let message = object["message"] as? [String: Any],
                       let usage = message["usage"] as? [String: Any] {
                        return [.usage(StreamUsage(
                            promptTokens: usage["input_tokens"] as? Int,
                            completionTokens: usage["output_tokens"] as? Int,
                            totalTokens: nil
                        ))]
                    }
                case "message_stop":
                    reader.sawDone = true
                case "message_delta":
                    reader.noteStop((object["delta"] as? [String: Any])?["stop_reason"] as? String)
                    if let usage = object["usage"] as? [String: Any] {
                        return [.usage(StreamUsage(
                            promptTokens: nil,
                            completionTokens: usage["output_tokens"] as? Int,
                            totalTokens: nil
                        ))]
                    }
                case "content_block_delta":
                    guard let delta = object["delta"] as? [String: Any] else { return [] }
                    switch delta["type"] as? String {
                    case "text_delta":
                        if let text = delta["text"] as? String, !text.isEmpty {
                            return [.text(text)]
                        }
                    case "thinking_delta":
                        if let thinking = delta["thinking"] as? String, !thinking.isEmpty {
                            return [.reasoning(thinking)]
                        }
                    default:
                        break
                    }
                default:
                    break
                }
                return []
            }
        )
    }

    private static func googleStream(
        provider: ProviderConfiguration,
        modelID: String,
        messages: [ChatRequestMessage],
        options: ChatRequestOptions
    ) -> AsyncThrowingStream<ChatStreamEvent, Error> {
        sseStream(
            provider: provider,
            requireCompleteSummary: options.requireCompleteSummary,
            request: tryResult {
                let apiKey = normalizedAPIKey(for: provider)
                let cleanedModelID = modelID.replacingOccurrences(of: "models/", with: "")
                let encodedModelID = cleanedModelID.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed)
                    ?? cleanedModelID
                let path = "/models/\(encodedModelID):streamGenerateContent"
                guard let base = endpoint(baseURL: provider.baseURL, path: path),
                      var components = URLComponents(url: base, resolvingAgainstBaseURL: false) else {
                    throw AIChatServiceError.invalidURL
                }
                components.queryItems = [
                    URLQueryItem(name: "alt", value: "sse"),
                    URLQueryItem(name: "key", value: apiKey)
                ]
                guard let url = components.url else { throw AIChatServiceError.invalidURL }
                var request = options.makeStreamRequest(url: url)
                var body: [String: Any] = [
                    "contents": geminiMessages(messages)
                ]
                if let systemPrompt = options.systemPrompt {
                    body["systemInstruction"] = ["parts": [["text": systemPrompt]]]
                }
                var generationConfig: [String: Any] = [:]
                if let temperature = options.temperature {
                    generationConfig["temperature"] = temperature
                }
                if let topP = options.topP {
                    generationConfig["topP"] = topP
                }
                if let maxTokens = options.maxTokens {
                    generationConfig["maxOutputTokens"] = maxTokens
                }
                if let thinkingBudget = options.thinkingBudget, thinkingBudget != 0 {
                    // Gemini 的 thinkingBudget = -1 表示动态思考（模型自动决定）。
                    generationConfig["thinkingConfig"] = [
                        "thinkingBudget": thinkingBudget,
                        "includeThoughts": true
                    ]
                }
                if !generationConfig.isEmpty {
                    body["generationConfig"] = generationConfig
                }
                applyCustomHeaders(provider, modelID: modelID, to: &request)
                mergeCustomBody(provider, modelID: modelID, into: &body)
                request.httpBody = try JSONSerialization.data(
                    withJSONObject: body,
                    options: [.sortedKeys]
                )
                return request
            },
            parse: { object, reader in
                var events: [ChatStreamEvent] = []
                let candidates = object["candidates"] as? [[String: Any]]
                reader.noteStop(candidates?.first?["finishReason"] as? String, geminiUsage: object["usageMetadata"])
                let content = candidates?.first?["content"] as? [String: Any]
                if let parts = content?["parts"] as? [[String: Any]] {
                    for part in parts {
                        guard let text = part["text"] as? String, !text.isEmpty else { continue }
                        events.append(part["thought"] as? Bool == true ? .reasoning(text) : .text(text))
                    }
                }
                if let usage = object["usageMetadata"] as? [String: Any] {
                    events.append(.usage(StreamUsage(
                        promptTokens: usage["promptTokenCount"] as? Int,
                        completionTokens: usage["candidatesTokenCount"] as? Int,
                        totalTokens: usage["totalTokenCount"] as? Int
                    )))
                }
                return events
            }
        )
    }

    private static func claudeMessages(_ messages: [ChatRequestMessage]) -> [[String: Any]] {
        messages.map { message in
            let role = message.role == "assistant" ? "assistant" : "user"
            if let blocks = message.contentBlocks, !blocks.isEmpty {
                return ["role": role, "content": blocks]
            }
            guard !message.images.isEmpty else {
                return ["role": role, "content": message.content]
            }
            var parts: [[String: Any]] = message.images.map { image in
                ["type": "image", "source": ["type": "base64", "media_type": image.mimeType, "data": image.base64Data]]
            }
            if !message.content.isEmpty {
                parts.append(["type": "text", "text": message.content])
            }
            return ["role": role, "content": parts]
        }
    }

    private static func geminiMessages(_ messages: [ChatRequestMessage]) -> [[String: Any]] {
        messages.map { message -> [String: Any] in
            let role = message.role == "assistant" ? "model" : "user"
            if let parts = message.geminiParts, !parts.isEmpty {
                return ["role": role, "parts": parts]
            }
            if let fcs = message.functionCalls, !fcs.isEmpty {
                let parts: [[String: Any]] = fcs.enumerated().map { index, call in
                    var value: [String: Any] = ["name": call.0, "args": call.1]
                    if let ids = message.geminiFunctionIDs, ids.indices.contains(index) { value["id"] = ids[index] }
                    return ["functionCall": value]
                }
                return ["role": "model", "parts": parts]
            }
            if let frs = message.functionResponses, !frs.isEmpty {
                let parts: [[String: Any]] = frs.enumerated().map { index, result in
                    let (name, content) = result
                    var responseDict: [String: Any] = ["name": name]
                    if let ids = message.geminiFunctionIDs, ids.indices.contains(index) { responseDict["id"] = ids[index] }
                    if let data = content.data(using: .utf8),
                       let parsed = try? JSONSerialization.jsonObject(with: data) {
                        responseDict["response"] = parsed
                    } else {
                        responseDict["response"] = ["result": content]
                    }
                    return ["functionResponse": responseDict]
                }
                return ["role": "user", "parts": parts]
            }
            var parts: [[String: Any]] = []
            if !message.content.isEmpty || message.images.isEmpty {
                parts.append(["text": message.content])
            }
            for image in message.images {
                parts.append(["inline_data": ["mime_type": image.mimeType, "data": image.base64Data]])
            }
            return ["role": role, "parts": parts]
        }
    }

    private static func openAIChatMessages(
        _ messages: [ChatRequestMessage], provider: ProviderConfiguration, modelID: String
    ) -> [[String: Any]] {
        let usesMistralFormat = MistralRequestPolicy.usesNativeChat(provider)
        let usesDeepSeekReasoning = !provider.isOpenRouter && !usesMistralFormat && (
            URL(string: provider.baseURL)?.host?.lowercased() == "api.deepseek.com"
            || modelID.lowercased().contains("deepseek")
        )
        return messages.map { message in
            if message.role == "tool", let callID = message.toolCallID {
                return ["role": "tool", "tool_call_id": callID, "content": message.content]
            }
            var result: [String: Any] = ["role": message.role, "content": message.content]
            if !message.images.isEmpty {
                var parts: [[String: Any]] = []
                if !message.content.isEmpty { parts.append(["type": "text", "text": message.content]) }
                parts.append(contentsOf: message.images.map {
                    ["type": "image_url", "image_url": ["url": "data:\($0.mimeType);base64,\($0.base64Data)"]]
                })
                result["content"] = parts
            }
            if message.role == "assistant" {
                if let calls = message.toolCallsJSON, !calls.isEmpty { result["tool_calls"] = calls }
                if usesMistralFormat, let blocks = message.contentBlocks, !blocks.isEmpty {
                    result["content"] = blocks
                } else if provider.isOpenRouter, message.toolCallsJSON?.isEmpty == false {
                    if let details = message.reasoningDetailsJSON, !details.isEmpty {
                        result["reasoning_details"] = details
                    } else if let reasoning = message.reasoning, !reasoning.isEmpty {
                        result["reasoning"] = reasoning
                    }
                } else if usesDeepSeekReasoning {
                    // Include even empty reasoning for old/non-thinking history; never invent it.
                    result["reasoning_content"] = message.reasoning ?? ""
                }
            }
            return result
        }
    }

    // MARK: - Provider Streams With Tools

    private static func openAIStreamWithTools(
        provider: ProviderConfiguration,
        modelID: String,
        messages: [ChatRequestMessage],
        options: ChatRequestOptions
    ) -> AsyncThrowingStream<ChatStreamEvent, Error> {
        return AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    let apiKey = normalizedAPIKey(for: provider)
                    let usesMistralFormat = MistralRequestPolicy.usesNativeChat(provider)
                    let path = provider.chatPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        ? "/chat/completions"
                        : provider.chatPath
                    guard let url = endpoint(baseURL: provider.baseURL, path: path) else {
                        throw AIChatServiceError.invalidURL
                    }
                    var request = options.makeStreamRequest(url: url)
                    request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")

                    var wireMessages = openAIChatMessages(messages, provider: provider, modelID: modelID)
                    if let systemPrompt = options.systemPrompt {
                        wireMessages.insert(["role": "system", "content": systemPrompt], at: 0)
                    }
                    var body: [String: Any] = [
                        "model": modelID,
                        "messages": wireMessages,
                        "stream": true
                    ]
                    if !provider.isOpenRouter && !usesMistralFormat {
                        body["stream_options"] = ["include_usage": true]
                    }
                    if let temperature = options.temperature { body["temperature"] = temperature }
                    if let topP = options.topP { body["top_p"] = topP }
                    if let maxTokens = options.maxTokens { body["max_tokens"] = maxTokens }
                    if let tools = options.tools, !tools.isEmpty { body["tools"] = tools }
                    applyCustomHeaders(provider, modelID: modelID, to: &request)
                    applyClaudePromptCaching(provider, modelID: modelID, into: &body)
                    mergeCustomBody(provider, modelID: modelID, into: &body)
                    try applyBuiltInSearch(provider, modelID: modelID, enabled: options.builtInSearch, into: &body)
                    applyOpenRouterImageOutput(provider, modelID: modelID, body: &body, request: &request)
                    applyOpenRouterReasoning(
                        provider,
                        thinkingBudget: options.thinkingBudget,
                        usesResponsesAPI: false,
                        into: &body
                    )
                    applyOpenRouterSession(provider, sessionID: options.sessionID, into: &body)
                    try applyOfficialOpenAI(provider, modelID: modelID, options: options, responses: false, body: &body, request: &request)
                    applyOpenRouterMultiImageRequestTimeout(
                        provider: provider,
                        messages: messages,
                        to: &request
                    )
                    request.httpBody = try JSONSerialization.data(
                        withJSONObject: body,
                        options: [.sortedKeys]
                    )

                    var imageDecoder = ChatImageStreamDecoder()
                    let (bytes, response) = try await makeSession(for: provider).bytes(for: request)
                    try await validateStreamingResponse(response, bytes: bytes)

                    var completedToolCalls = false
                    var toolCallAccumulator: [Int: (id: String?, name: String, args: String)] = [:]
                    var openRouterReasoningDetails: [[String: Any]] = []
                    var mistralContentBlocks: [[String: Any]] = []

                    var search = NativeSearchObserver()

                    var events = ChatEventReader(bytes)
                    defer { events.close() }
                    while let object = try await events.next() {

                        if let update = search.chat(object) {
                            continuation.yield(.nativeSearch(update))
                        }
                        for event in try imageDecoder.events(from: object) {
                            continuation.yield(event)
                        }
                        if let usage = object["usage"] as? [String: Any] {
                            let event = ChatStreamEvent.usage(StreamUsage(
                                promptTokens: integerValue(usage["prompt_tokens"]),
                                completionTokens: integerValue(usage["completion_tokens"]),
                                cachedTokens: cachedPromptTokens(in: usage),
                                cacheWriteTokens: cacheWriteTokens(in: usage),
                                cacheWrite30mTokens: cacheWriteTokens(in: usage, lifetime: "ttl_30m_tokens"),
                                cacheWrite12hTokens: cacheWriteTokens(in: usage, lifetime: "ttl_12h_tokens"),
                                totalTokens: integerValue(usage["total_tokens"])
                            ))
                            continuation.yield(event)
                        }
                        let choice = (object["choices"] as? [[String: Any]])?.first
                        events.noteStop(choice?["finish_reason"] as? String)
                        guard let choice else { continue }
                        let delta = choice["delta"] as? [String: Any]
                            ?? choice["message"] as? [String: Any] ?? [:]

                        if provider.isOpenRouter,
                           let details = delta["reasoning_details"] as? [[String: Any]],
                           !details.isEmpty {
                            openRouterReasoningDetails.append(contentsOf: details)
                        }
                        if usesMistralFormat {
                            if let blocks = delta["content"] as? [[String: Any]] { mistralContentBlocks += blocks }
                            else if let text = delta["content"] as? String, !text.isEmpty { mistralContentBlocks.append(["type": "text", "text": text]) }
                        }
                        for event in chatCompletionContentEvents(in: delta) { continuation.yield(event) }

                        if let toolCalls = delta["tool_calls"] as? [[String: Any]] {
                            for (position, tc) in toolCalls.enumerated() {
                                let idx = tc["index"] as? Int ?? position
                                let fn = tc["function"] as? [String: Any] ?? [:]
                                let existing = toolCallAccumulator[idx]
                                let id = (tc["id"] as? String).flatMap { $0.isEmpty ? nil : $0 }
                                let name = (fn["name"] as? String).flatMap { $0.isEmpty ? nil : $0 }
                                if let name, existing?.name != name {
                                    continuation.yield(.preparingTool(idx, name))
                                }
                                toolCallAccumulator[idx] = (
                                    id: id ?? existing?.id,
                                    name: name ?? existing?.name ?? "",
                                    args: (existing?.args ?? "") + (fn["arguments"] as? String ?? "")
                                )
                            }
                        }

                        if let reason = choice["finish_reason"] as? String, !toolCallAccumulator.isEmpty {
                            guard reason == "tool_calls" || reason == "stop" else { throw AIChatServiceError.incompleteToolCall }
                            completedToolCalls = true
                            break
                        }
                    }

                    try events.validate(provider)
                    if !toolCallAccumulator.isEmpty {
                        guard completedToolCalls else { throw AIChatServiceError.incompleteToolCall }
                        var calls: [ToolCallInfo] = []
                        for (index, entry) in toolCallAccumulator
                            .sorted(by: { $0.key < $1.key })
                            .enumerated() {
                            let value = entry.value
                            guard !value.name.isEmpty else { throw AIChatServiceError.incompleteToolCall }
                            let args = try toolArguments(value.args)
                            let fallback = usesMistralFormat
                                ? String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(9))
                                : "call_\(UUID().uuidString.prefix(8))"
                            let id = value.id ?? fallback
                            var metadata: [String: Any] = [:]
                            if index == 0, !openRouterReasoningDetails.isEmpty {
                                metadata["openrouter_reasoning_details"] = openRouterReasoningDetails
                            }
                            if index == 0, !mistralContentBlocks.isEmpty { metadata["mistral_chat_content"] = mistralContentBlocks }
                            calls.append(
                                ToolCallInfo(
                                    id: id,
                                    name: value.name,
                                    arguments: args,
                                    metadata: metadata.isEmpty ? nil : metadata
                                )
                            )
                        }
                        let event = ChatStreamEvent.toolCalls(calls)
                        continuation.yield(event)
                    }
                    continuation.finish()
                } catch is CancellationError {
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    private static func claudeStreamWithTools(
        provider: ProviderConfiguration,
        modelID: String,
        messages: [ChatRequestMessage],
        options: ChatRequestOptions
    ) -> AsyncThrowingStream<ChatStreamEvent, Error> {
        return AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    let apiKey = normalizedAPIKey(for: provider)
                    guard let url = endpoint(baseURL: provider.baseURL, path: "/messages") else {
                        throw AIChatServiceError.invalidURL
                    }
                    var request = options.makeStreamRequest(url: url)
                    request.setValue(apiKey, forHTTPHeaderField: "x-api-key")
                    request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")

                    let thinkingBudget = options.thinkingBudget ?? 0
                    let thinkingEnabled = thinkingBudget != 0
                    let (claudeBudget, maxTokens) = options.claudeTokenLimits

                    var body: [String: Any] = [
                        "model": modelID,
                        "messages": claudeMessages(messages),
                        "max_tokens": maxTokens,
                        "stream": true
                    ]
                    if let systemPrompt = options.systemPrompt { body["system"] = systemPrompt }
                    if thinkingEnabled {
                        body["thinking"] = ["type": "enabled", "budget_tokens": claudeBudget]
                    } else {
                        if let temperature = options.temperature { body["temperature"] = temperature }
                        if let topP = options.topP { body["top_p"] = topP }
                    }
                    var allClaudeTools: [[String: Any]] = []
                    if let tools = options.tools, !tools.isEmpty {
                        let claudeTools: [[String: Any]] = tools.compactMap { tool in
                            guard let fn = tool["function"] as? [String: Any] else { return nil }
                            var ct: [String: Any] = ["name": fn["name"] ?? ""]
                            if let desc = fn["description"] { ct["description"] = desc }
                            if let params = fn["parameters"] { ct["input_schema"] = params }
                            return ct
                        }
                        allClaudeTools.append(contentsOf: claudeTools)
                    }
                    if !allClaudeTools.isEmpty { body["tools"] = allClaudeTools }
                    applyCustomHeaders(provider, modelID: modelID, to: &request)
                    applyClaudePromptCaching(provider, modelID: modelID, into: &body)
                    mergeCustomBody(provider, modelID: modelID, into: &body)
                    try applyBuiltInSearch(provider, modelID: modelID, enabled: options.builtInSearch, into: &body)
                    request.httpBody = try JSONSerialization.data(
                        withJSONObject: body,
                        options: [.sortedKeys]
                    )

                    let (bytes, response) = try await makeSession(for: provider).bytes(for: request)
                    try await validateStreamingResponse(response, bytes: bytes)

                    var messageStopped = false
                    var currentBlockType: String?
                    var currentBlock: [String: Any]?
                    var replayBlocks: [[String: Any]] = []
                    var currentToolID = ""
                    var currentToolName = ""
                    var currentToolArgsBuffer = ""
                    var pendingToolCalls: [ToolCallInfo] = []

                    var search = NativeSearchObserver()

                    var events = ChatEventReader(bytes)
                    defer { events.close() }
                    while let object = try await events.next() {

                        let eventType = object["type"] as? String ?? ""

                        if let update = search.claude(object) {
                            continuation.yield(.nativeSearch(update))
                        }
                        switch eventType {
                        case "message_start":
                            if let message = object["message"] as? [String: Any],
                               let usage = message["usage"] as? [String: Any] {
                                let event = ChatStreamEvent.usage(StreamUsage(
                                    promptTokens: usage["input_tokens"] as? Int,
                                    completionTokens: usage["output_tokens"] as? Int
                                ))
                                continuation.yield(event)
                            }
                        case "message_stop":
                            messageStopped = true
                            events.sawDone = true
                        case "message_delta":
                            events.noteStop((object["delta"] as? [String: Any])?["stop_reason"] as? String)
                            if let usage = object["usage"] as? [String: Any] {
                                let event = ChatStreamEvent.usage(StreamUsage(
                                    promptTokens: nil,
                                    completionTokens: usage["output_tokens"] as? Int
                                ))
                                continuation.yield(event)
                            }
                        case "content_block_start":
                            if let block = object["content_block"] as? [String: Any] {
                                let blockType = block["type"] as? String ?? ""
                                currentBlockType = blockType
                                currentBlock = block
                                currentToolArgsBuffer = ""
                                if blockType == "tool_use" {
                                    currentToolID = block["id"] as? String ?? ""
                                    currentToolName = block["name"] as? String ?? ""
                                    if !currentToolName.isEmpty {
                                        continuation.yield(.preparingTool(pendingToolCalls.count, currentToolName))
                                    }
                                    currentToolArgsBuffer = ""
                                }
                            }
                        case "content_block_delta":
                            if let delta = object["delta"] as? [String: Any] {
                                let deltaType = delta["type"] as? String ?? ""
                                switch deltaType {
                                case "signature_delta":
                                    let previous = currentBlock?["signature"] as? String ?? ""
                                    currentBlock?["signature"] = previous + (delta["signature"] as? String ?? "")
                                case "text_delta":
                                    let previous = currentBlock?["text"] as? String ?? ""
                                    currentBlock?["text"] = previous + (delta["text"] as? String ?? "")
                                    if let text = delta["text"] as? String, !text.isEmpty {
                                        let event = ChatStreamEvent.text(text)
                                        continuation.yield(event)
                                    }
                                case "thinking_delta":
                                    let previous = currentBlock?["thinking"] as? String ?? ""
                                    currentBlock?["thinking"] = previous + (delta["thinking"] as? String ?? "")
                                    if let thinking = delta["thinking"] as? String, !thinking.isEmpty {
                                        let event = ChatStreamEvent.reasoning(thinking)
                                        continuation.yield(event)
                                    }
                                case "input_json_delta":
                                    if let partial = delta["partial_json"] as? String {
                                        currentToolArgsBuffer += partial
                                    }
                                default:
                                    break
                                }
                            }
                        case "content_block_stop":
                            if currentBlockType == "tool_use" {
                                guard !currentToolID.isEmpty, !currentToolName.isEmpty else { throw AIChatServiceError.incompleteToolCall }
                                let args: [String: Any]
                                if currentToolArgsBuffer.isEmpty, let input = currentBlock?["input"] as? [String: Any] {
                                    args = input
                                } else {
                                    args = try toolArguments(currentToolArgsBuffer)
                                }
                                currentBlock?["input"] = args
                                pendingToolCalls.append(ToolCallInfo(id: currentToolID, name: currentToolName, arguments: args))
                            }
                            if currentBlockType != "tool_use", !currentToolArgsBuffer.isEmpty,
                               let input = try? toolArguments(currentToolArgsBuffer) {
                                currentBlock?["input"] = input
                            }
                            if let block = currentBlock { replayBlocks.append(block) }
                            currentBlock = nil
                            currentBlockType = nil
                        default:
                            break
                        }
                    }

                    try events.validate(provider)
                    guard currentBlockType != "tool_use" else { throw AIChatServiceError.incompleteToolCall }
                    if !pendingToolCalls.isEmpty {
                        guard messageStopped, events.reason == "tool_use" else { throw AIChatServiceError.incompleteToolCall }
                        pendingToolCalls[0].metadata = ["claude_content_blocks": replayBlocks]
                        let event = ChatStreamEvent.toolCalls(pendingToolCalls)
                        continuation.yield(event)
                    }
                    continuation.finish()
                } catch is CancellationError {
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    private static func googleStreamWithTools(
        provider: ProviderConfiguration,
        modelID: String,
        messages: [ChatRequestMessage],
        options: ChatRequestOptions
    ) -> AsyncThrowingStream<ChatStreamEvent, Error> {
        return AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    let apiKey = normalizedAPIKey(for: provider)
                    let cleanedModelID = modelID.replacingOccurrences(of: "models/", with: "")
                    let encodedModelID = cleanedModelID.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? cleanedModelID
                    let path = "/models/\(encodedModelID):streamGenerateContent"
                    guard let base = endpoint(baseURL: provider.baseURL, path: path),
                          var components = URLComponents(url: base, resolvingAgainstBaseURL: false) else {
                        throw AIChatServiceError.invalidURL
                    }
                    components.queryItems = [
                        URLQueryItem(name: "alt", value: "sse"),
                        URLQueryItem(name: "key", value: apiKey)
                    ]
                    guard let url = components.url else { throw AIChatServiceError.invalidURL }
                    var request = options.makeStreamRequest(url: url)

                    var body: [String: Any] = [
                        "contents": geminiMessages(messages)
                    ]
                    if let systemPrompt = options.systemPrompt {
                        body["systemInstruction"] = ["parts": [["text": systemPrompt]]]
                    }
                    var generationConfig: [String: Any] = [:]
                    if let temperature = options.temperature { generationConfig["temperature"] = temperature }
                    if let topP = options.topP { generationConfig["topP"] = topP }
                    if let maxTokens = options.maxTokens { generationConfig["maxOutputTokens"] = maxTokens }
                    if let thinkingBudget = options.thinkingBudget, thinkingBudget != 0 {
                        generationConfig["thinkingConfig"] = ["thinkingBudget": thinkingBudget, "includeThoughts": true]
                    }
                    if !generationConfig.isEmpty { body["generationConfig"] = generationConfig }

                    var geminiToolsArray: [[String: Any]] = []
                    if let tools = options.tools, !tools.isEmpty {
                        let declarations: [[String: Any]] = tools.compactMap { tool in
                            guard let fn = tool["function"] as? [String: Any] else { return nil }
                            var decl: [String: Any] = ["name": fn["name"] ?? ""]
                            if let desc = fn["description"] { decl["description"] = desc }
                            if let params = fn["parameters"] { decl["parameters"] = params }
                            return decl
                        }
                        if !declarations.isEmpty {
                            geminiToolsArray.append(["functionDeclarations": declarations])
                        }
                    }
                    if !geminiToolsArray.isEmpty {
                        body["tools"] = geminiToolsArray
                    }
                    applyCustomHeaders(provider, modelID: modelID, to: &request)
                    mergeCustomBody(provider, modelID: modelID, into: &body)
                    try applyBuiltInSearch(provider, modelID: modelID, enabled: options.builtInSearch, into: &body)
                    request.httpBody = try JSONSerialization.data(
                        withJSONObject: body,
                        options: [.sortedKeys]
                    )

                    let (bytes, response) = try await makeSession(for: provider).bytes(for: request)
                    try await validateStreamingResponse(response, bytes: bytes)

                    var pendingToolCalls: [ToolCallInfo] = []
                    var replayParts: [[String: Any]] = []

                    var search = NativeSearchObserver()

                    var events = ChatEventReader(bytes)
                    defer { events.close() }
                    while let object = try await events.next() {

                        let candidates = object["candidates"] as? [[String: Any]]
                        if let candidate = candidates?.first, let update = search.google(candidate) {
                            continuation.yield(.nativeSearch(update))
                        }
                        events.noteStop(candidates?.first?["finishReason"] as? String, geminiUsage: object["usageMetadata"])
                        let content = candidates?.first?["content"] as? [String: Any]
                        if let parts = content?["parts"] as? [[String: Any]] {
                            replayParts.append(contentsOf: parts)
                            for part in parts {
                                if let text = part["text"] as? String, !text.isEmpty {
                                    let event: ChatStreamEvent = part["thought"] as? Bool == true
                                        ? .reasoning(text)
                                        : .text(text)
                                    continuation.yield(event)
                                }
                                if let fc = part["functionCall"] as? [String: Any] {
                                    guard let name = fc["name"] as? String, !name.isEmpty,
                                          fc["args"] == nil || fc["args"] is [String: Any] else {
                                        throw AIChatServiceError.incompleteToolCall
                                    }
                                    let args = fc["args"] as? [String: Any] ?? [:]
                                    let providerID = fc["id"] as? String
                                    let id = providerID ?? "gemini_\(UUID().uuidString.prefix(8))"
                                    continuation.yield(.preparingTool(pendingToolCalls.count, name))
                                    pendingToolCalls.append(ToolCallInfo(id: id, name: name, arguments: args,
                                        metadata: providerID.map { ["gemini_call_id": $0] }))
                                }
                            }
                        }
                        if let usage = object["usageMetadata"] as? [String: Any] {
                            let event = ChatStreamEvent.usage(StreamUsage(
                                promptTokens: usage["promptTokenCount"] as? Int,
                                completionTokens: usage["candidatesTokenCount"] as? Int,
                                totalTokens: usage["totalTokenCount"] as? Int
                            ))
                            continuation.yield(event)
                        }
                    }

                    try events.validate(provider)
                    if !pendingToolCalls.isEmpty {
                        guard events.reason == "STOP" else { throw AIChatServiceError.incompleteToolCall }
                        var metadata = pendingToolCalls[0].metadata ?? [:]
                        metadata["gemini_parts"] = replayParts
                        pendingToolCalls[0].metadata = metadata
                        let event = ChatStreamEvent.toolCalls(pendingToolCalls)
                        continuation.yield(event)
                    }
                    continuation.finish()
                } catch is CancellationError {
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// AsyncBytes.lines discards blank lines, which separate SSE events. Keep these
    /// boundaries so a partial JSON value never borrows data from another event.
    private struct ChatEventReader {
        private var input: URLSession.AsyncBytes.AsyncIterator
        private var line: [UInt8] = []
        private var afterCR = false
        private var firstLine = true
        private let task: URLSessionTask
        private var usageDeadline: Task<Void, Error>?
        private(set) var reason: String?
        private var conflictingReasons = false
        var sawDone = false

        init(_ bytes: URLSession.AsyncBytes) {
            input = bytes.makeAsyncIterator()
            task = bytes.task
        }

        func close() {
            usageDeadline?.cancel()
            task.cancel()
        }

        // Usage can follow a stop reason (even an initial usage estimate).
        // End immediately on a terminal event or EOF. Bound metadata-only
        // waiting without imposing any deadline on text, reasoning or tools.
        mutating func noteStop(_ value: String?, geminiUsage: Any? = nil) {
            if let value {
                let value = value.trimmingCharacters(in: .whitespacesAndNewlines)
                switch value.lowercased() {
                case "", "null", "none", "finish_reason_unspecified": break
                default:
                    if let reason, reason.lowercased() != value.lowercased() { conflictingReasons = true }
                    reason = value
                }
            }
            guard let reason else { return }
            if let usage = geminiUsage as? [String: Any], !usage.isEmpty {
                sawDone = true
            } else if usageDeadline == nil, reason != "tool_use", reason != "tool_calls" {
                usageDeadline = Task { [task] in
                    try await Task.sleep(for: .milliseconds(350), tolerance: .milliseconds(5))
                    task.cancel()
                }
            }
        }

        func validate(_ provider: ProviderConfiguration, summary: Bool = false) throws {
            try Task.checkCancellation()
            if let reason = reason?.lowercased() {
                if summary && !["stop", "end_turn", "stop_sequence"].contains(reason) { throw truncatedSummaryError() }
                if conflictingReasons || (provider.type == .google && reason != "stop") ||
                    ["length", "model_length", "max_tokens", "max_output_tokens", "model_context_window_exceeded",
                     "content_filter", "error", "cancelled", "pause_turn"].contains(reason) {
                    throw AIChatServiceError.incompleteReply
                }
            } else if !sawDone {
                if summary { throw truncatedSummaryError() }
                // Unrecognized compatible gateways may legitimately end with bare EOF.
                let host = task.originalRequest?.url?.host?.lowercased()
                if host == "openrouter.ai" || host == URL(string: provider.type.defaultBaseURL)?.host {
                    throw AIChatServiceError.incompleteReply
                }
            }
        }

        mutating func next() async throws -> [String: Any]? {
            guard !sawDone else { return nil }
            var pending = Data()
            var event: String?
            while true {
                let byte: UInt8?
                do { byte = try await input.next() }
                catch let error as URLError where error.code == .cancelled && usageDeadline != nil {
                    try Task.checkCancellation()
                    return nil
                }
                if let byte {
                    if afterCR && byte == 10 { afterCR = false; continue }
                    afterCR = byte == 13
                    if byte != 10 && byte != 13 {
                        line.append(byte)
                        continue
                    }
                }
                try Task.checkCancellation()
                // Reuse ordinary SSE lines, but release large image payload buffers.
                defer { line.removeAll(keepingCapacity: line.capacity <= 32_768) }
                if firstLine {
                    firstLine = false
                    if line.starts(with: [0xEF, 0xBB, 0xBF]) { line.removeFirst(3) }
                }
                if line.isEmpty {
                    if !pending.isEmpty {
                        guard let object = try decode(pending, event: event) else {
                            throw AIChatServiceError.invalidResponse
                        }
                        return object
                    }
                    if byte == nil { return nil }
                    event = nil
                    continue
                }
                if line.starts(with: "event:".utf8) {
                    event = String(decoding: line.dropFirst(6), as: UTF8.self).trimmingCharacters(in: .whitespaces)
                    continue
                }
                guard line.starts(with: "data:".utf8) else { continue }
                var start = 5
                while start < line.count && (line[start] == 32 || line[start] == 9) { start += 1 }
                let value = line[start...]
                if pending.isEmpty {
                    guard !value.isEmpty else { continue }
                    if value.first == 91, value.starts(with: "[DONE]".utf8),
                       value.dropFirst(6).allSatisfy({ $0 == 32 || $0 == 9 }) {
                        sawDone = true
                        return nil
                    }
                    // Gateways can omit blank separators between complete objects.
                    // Keep single-line replies immediate, even before the next line arrives.
                    pending = Data(value)
                    if let object = try decode(pending, event: event) { return object }
                } else {
                    pending.append(10)
                    pending.append(contentsOf: value)
                }
                // Only incomplete events are retained across lines.
                guard pending.count <= 96 * 1024 * 1024 else { throw AIChatServiceError.invalidResponse }
            }
        }

        private func decode(_ data: Data, event: String?) throws -> [String: Any]? {
            guard var object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
            if object["type"] == nil, let event, !event.isEmpty { object["type"] = event }
            if let error = object["error"], error is [String: Any] || (error as? String)?.isEmpty == false {
                throw streamError(object)
            }
            if object["type"] as? String == "error" { throw streamError(object) }
            return object
        }
    }

    private static func truncatedSummaryError() -> AIChatServiceError {
        .providerStreamError(ErrorLocalization.lookup("模型未完整返回摘要"))
    }

    private static func sseStream(
        provider: ProviderConfiguration,
        requireCompleteSummary: Bool,
        receivesChatImages: Bool = false,
        request: Result<URLRequest, Error>,
        parse: @escaping @Sendable ([String: Any], inout ChatEventReader) throws -> [ChatStreamEvent]
    ) -> AsyncThrowingStream<ChatStreamEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    let request = try request.get()
                    var imageDecoder = ChatImageStreamDecoder()
                    let (bytes, response) = try await makeSession(for: provider).bytes(for: request)
                    try await validateStreamingResponse(response, bytes: bytes)

                    var events = ChatEventReader(bytes)
                    defer { events.close() }
                    while let object = try await events.next() {
                        let imageEvents = receivesChatImages ? try imageDecoder.events(from: object) : []
                        for event in try parse(object, &events) + imageEvents {
                            continuation.yield(event)
                        }
                    }
                    try events.validate(provider, summary: requireCompleteSummary)
                    continuation.finish()
                } catch is CancellationError {
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// 全局网络代理生效时走自定义 session。
    private static func makeSession(for provider: ProviderConfiguration) -> URLSession {
        let proxy = provider.proxy.isUsable
            ? ProxySettings(enabled: true, host: provider.proxy.host, port: provider.proxy.port)
            : AppPreferences.loadProxySettings()
        guard proxy.isUsable, let port = Int(proxy.port) else { return .shared }
        let host = proxy.host.trimmingCharacters(in: .whitespaces)
        let configuration = URLSessionConfiguration.default
        configuration.connectionProxyDictionary = [
            "HTTPEnable": true,
            "HTTPProxy": host,
            "HTTPPort": port,
            "HTTPSEnable": true,
            "HTTPSProxy": host,
            "HTTPSPort": port
        ]
        return URLSession(configuration: configuration)
    }

    private static func normalizedAPIKey(for provider: ProviderConfiguration) -> String {
        if provider.multiKeyEnabled,
           let selected = provider.enabledAPIKeys.randomElement() {
            return selected.key.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return provider.apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func applyBuiltInSearch(
        _ provider: ProviderConfiguration,
        modelID: String,
        enabled: Bool,
        into body: inout [String: Any]
    ) throws {
        guard enabled else { return }
        var tools = body["tools"] as? [[String: Any]] ?? []
        let searchTool: [String: Any]
        switch provider.type {
        case .claude:
            guard !tools.contains(where: { ($0["type"] as? String)?.hasPrefix("web_search_") == true }) else { return }
            searchTool = ["type": "web_search_20250305", "name": "web_search"]
        case .google:
            // Opt into typed server tool parts on Google's Gemini 3 beta API.
            // Do not send this flag to older models or third-party gateways.
            let model = modelID.lowercased().split(separator: "/").last ?? ""
            if let base = URL(string: provider.baseURL), base.host?.lowercased() == "generativelanguage.googleapis.com",
               base.path.split(separator: "/").last == "v1beta",
               model == "gemini-3" || model.hasPrefix("gemini-3.") || model.hasPrefix("gemini-3-"),
               body["tool_config"] == nil, body["toolConfig"] == nil || body["toolConfig"] is [String: Any] {
                var config = body["toolConfig"] as? [String: Any] ?? [:]
                if config["includeServerSideToolInvocations"] == nil && config["include_server_side_tool_invocations"] == nil {
                    config["includeServerSideToolInvocations"] = true
                    body["toolConfig"] = config
                }
            }
            guard !tools.contains(where: { $0["google_search"] != nil || $0["googleSearch"] != nil }) else { return }
            searchTool = ["google_search": [String: Any]()]
        case .mistral:
            // Native search is supplied by MistralRequestPolicy to Conversations,
            // never as a Chat Completions tool.
            throw AIChatServiceError.unsupportedBuiltInSearch
        case .openAI:
            if provider.isOpenRouter {
                guard !tools.contains(where: { $0["type"] as? String == "openrouter:web_search" }) else { return }
                searchTool = ["type": "openrouter:web_search", "parameters": ["engine": "native"]]
            } else {
                guard usesOpenAIResponses(provider: provider, modelID: modelID, builtInSearch: true) else {
                    throw AIChatServiceError.unsupportedBuiltInSearch
                }
                guard !tools.contains(where: { ["web_search", "web_search_preview"].contains($0["type"] as? String ?? "") }) else { return }
                searchTool = ["type": "web_search"]
            }
        }
        tools.append(searchTool)
        body["tools"] = tools
    }

    private static func applyClaudePromptCaching(
        _ provider: ProviderConfiguration,
        modelID: String,
        into body: inout [String: Any]
    ) {
        guard provider.claudePromptCachingEnabled else { return }
        let normalizedModelID = modelID.lowercased()
        let isClaudeModel = normalizedModelID.contains("claude")
            || normalizedModelID.contains("anthropic/")
        guard provider.type == .claude || (provider.isOpenRouter && isClaudeModel) else { return }

        var cacheControl: [String: Any] = ["type": "ephemeral"]
        if provider.claudePromptCachingTTL == .oneHour {
            cacheControl["ttl"] = ProviderPromptCacheTTL.oneHour.rawValue
        }
        body["cache_control"] = cacheControl
    }

    private static func applyOfficialOpenAI(
        _ provider: ProviderConfiguration,
        modelID: String,
        options: ChatRequestOptions,
        responses: Bool,
        body: inout [String: Any],
        request: inout URLRequest
    ) throws {
        if provider.isOfficialOpenAI {
            OpenAIRequestPolicy.configureImageTool(
                body: &body, enabled: responses && options.builtInImageGeneration,
                official: true
            )
        }
        if provider.isOpenRouter, options.externalImageGeneration {
            body["modalities"] = ["text"]
        }
        guard provider.isOfficialOpenAI else { return }
        let cacheKey = options.sessionID.map { session in
            let identity = Data((provider.id.uuidString + ":" + session).utf8)
            // OpenAI limits prompt_cache_key to 64 characters. The full hex
            // digest already uses all 64; scope is encoded in the hashed input.
            return SHA256.hash(data: identity).map { String(format: "%02x", $0) }.joined()
        }
        try OpenAIRequestPolicy.apply(
            body: &body, model: modelID, responses: responses,
            budget: options.thinkingBudget, tier: provider.openAIServiceTier,
            retention: provider.models.first(where: { $0.id == (body["model"] as? String ?? modelID) })?.openAICacheRetentionOverride ?? provider.openAICacheRetention, cacheKey: cacheKey
        )
        if body["service_tier"] as? String == "flex" {
            request.timeoutInterval = max(request.timeoutInterval, 900)
        }
    }

    private static func applyOpenRouterSession(
        _ provider: ProviderConfiguration,
        sessionID: String?,
        into body: inout [String: Any]
    ) {
        guard provider.isOpenRouter, body["session_id"] == nil else { return }
        let normalized = sessionID?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !normalized.isEmpty else { return }
        body["session_id"] = String(normalized.prefix(256))
    }

    private static func applyOpenRouterReasoning(
        _ provider: ProviderConfiguration,
        thinkingBudget: Int?,
        usesResponsesAPI: Bool,
        into body: inout [String: Any]
    ) {
        guard provider.isOpenRouter,
              body["reasoning"] == nil,
              body["include_reasoning"] == nil,
              body["reasoning_effort"] == nil,
              let thinkingBudget,
              thinkingBudget != 0 else { return }

        if usesResponsesAPI {
            let effort: String
            switch thinkingBudget {
            case ..<0:
                effort = "medium"
            case ...1_024:
                effort = "minimal"
            case ...2_048:
                effort = "low"
            case ...8_192:
                effort = "medium"
            default:
                effort = "high"
            }
            body["reasoning"] = ["effort": effort]
        } else if thinkingBudget < 0 {
            body["reasoning"] = ["enabled": true, "exclude": false]
        } else {
            body["reasoning"] = ["max_tokens": thinkingBudget, "exclude": false]
        }
    }

    /// OpenRouter may stream plaintext via `reasoning`/`reasoning_content`, or
    /// normalized summary/text blocks via `reasoning_details`. Prefer the direct
    /// field when both are present so the same reasoning is not rendered twice.
    private static func mistralConversationsStream(
        provider: ProviderConfiguration, modelID: String,
        messages: [ChatRequestMessage], options: ChatRequestOptions
    ) -> AsyncThrowingStream<ChatStreamEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    var custom: [String: Any] = [:]
                    mergeCustomBody(provider, modelID: modelID, into: &custom)
                    let body = MistralRequestPolicy.body(provider: provider, modelID: modelID,
                                                        messages: messages, options: options, custom: custom)
                    guard let url = endpoint(baseURL: MistralRequestPolicy.conversationsBaseURL(provider), path: "/conversations") else {
                        throw AIChatServiceError.invalidURL
                    }
                    var request = options.makeStreamRequest(url: url)
                    let apiKey = normalizedAPIKey(for: provider)
                    request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
                    applyCustomHeaders(provider, modelID: modelID, to: &request)
                    request.httpBody = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
                    let (bytes, response) = try await makeSession(for: provider).bytes(for: request)
                    try await validateStreamingResponse(response, bytes: bytes)
                    var decoder = MistralConversationDecoder()
                    var eventName = ""
                    var pending = ""
                    for try await line in bytes.lines {
                        try Task.checkCancellation()
                        if line.hasPrefix("event:") { eventName = String(line.dropFirst(6)).trimmingCharacters(in: .whitespaces); continue }
                        guard line.hasPrefix("data:") else { continue }
                        let fragment = String(line.dropFirst(5)).trimmingCharacters(in: .whitespaces)
                        if fragment == "[DONE]" { break }
                        pending += (pending.isEmpty ? "" : "\n") + fragment
                        guard let data = pending.data(using: .utf8),
                              var object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                            if pending.utf8.count > 2_000_000 { throw AIChatServiceError.invalidResponse }
                            continue
                        }
                        pending = ""
                        if object["type"] == nil { object["type"] = eventName }
                        for event in try decoder.consume(object) { continuation.yield(event) }
                        if decoder.finished { break }
                    }
                    try Task.checkCancellation()
                    let calls = try decoder.toolCalls()
                    for file in decoder.files {
                        for event in try await mistralFileEvents(file, provider: provider, modelID: modelID, apiKey: apiKey) { continuation.yield(event) }
                    }
                    if !calls.isEmpty { continuation.yield(.toolCalls(calls)) }
                    continuation.finish()
                } catch is CancellationError { continuation.finish() }
                catch { continuation.finish(throwing: userFacingStreamError(error, messages: messages)) }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    private static func mistralFileEvents(_ file: [String: Any], provider: ProviderConfiguration, modelID: String, apiKey: String) async throws -> [ChatStreamEvent] {
        let value: String
        if let id = file["file_id"] as? String {
            guard id.range(of: #"^[A-Za-z0-9_-]+$"#, options: .regularExpression) != nil else { throw AIChatServiceError.invalidResponse }
            guard let url = endpoint(baseURL: MistralRequestPolicy.conversationsBaseURL(provider), path: "/files/\(id)/url") else {
                throw AIChatServiceError.invalidURL
            }
            var request = URLRequest(url: url)
            request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
            applyCustomHeaders(provider, modelID: modelID, to: &request)
            let (data, response) = try await makeSession(for: provider).data(for: request, delegate: MistralFileTransfer.delegate)
            try validate(response, body: data)
            guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let signed = object["url"] as? String else { throw AIChatServiceError.invalidResponse }
            value = signed
        } else if let signed = file["file_url"] as? String { value = signed }
        else { throw AIChatServiceError.invalidResponse }
        guard let url = URL(string: value),
              url.scheme?.lowercased() == "https", url.host != nil else { throw AIChatServiceError.invalidResponse }
        let rawName = (file["file_name"] as? String ?? "").replacingOccurrences(of: "\\\\", with: "/")
        let name = (rawName as NSString).lastPathComponent
        let type = (file["file_type"] as? String ?? "").lowercased()
        let ext = (name as NSString).pathExtension.lowercased()
        let isImage = type.hasPrefix("image/") || ["png", "jpg", "jpeg", "webp", "gif"].contains(ext)
        // Signed storage uses a fresh request, without the service's credentials.
        let (temporary, response) = try await makeSession(for: provider).download(
            for: URLRequest(url: url), delegate: MistralFileTransfer.delegate
        )
        do {
            try Task.checkCancellation()
            try validate(response)
            let size = try temporary.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
            guard size > 0, size <= MistralFileTransfer.maximumBytes else { throw AIChatServiceError.invalidResponse }
            if isImage {
                let image = try Data(contentsOf: temporary, options: .mappedIfSafe)
                try? FileManager.default.removeItem(at: temporary)
                return [.generatedImage(image, mimeType: response.mimeType ?? (ext == "jpg" ? "image/jpeg" : "image/\\(ext)"))]
            }
            let file = GeneratedChatFile(url: temporary, name: name.isEmpty ? ErrorLocalization.lookup("生成的文件") : name,
                                         mimeType: response.mimeType, byteCount: size)
            return [.generatedFile(file)]
        } catch {
            try? FileManager.default.removeItem(at: temporary)
            throw error
        }
    }

    private static func chatCompletionContentEvents(in delta: [String: Any]) -> [ChatStreamEvent] {
        let reasoning = visibleReasoningChunks(in: delta)
        var events = reasoning.map(ChatStreamEvent.reasoning)
        if let text = delta["content"] as? String, !text.isEmpty { events.append(.text(text)) }
        else if let blocks = delta["content"] as? [[String: Any]] {
            for block in blocks {
                if block["type"] as? String == "text", let text = block["text"] as? String, !text.isEmpty {
                    events.append(.text(text))
                } else if block["type"] as? String == "thinking", reasoning.isEmpty {
                    for part in block["thinking"] as? [[String: Any]] ?? [] {
                        if part["type"] as? String == "text", let text = part["text"] as? String, !text.isEmpty { events.append(.reasoning(text)) }
                    }
                }
            }
        }
        return events
    }

    private static func visibleReasoningChunks(in delta: [String: Any]) -> [String] {
        if let direct = (delta["reasoning_content"] as? String)
            ?? (delta["reasoning"] as? String),
           !direct.isEmpty {
            return [direct]
        }

        guard let details = delta["reasoning_details"] as? [[String: Any]] else {
            return []
        }
        return details.compactMap { detail in
            switch detail["type"] as? String {
            case "reasoning.summary":
                return detail["summary"] as? String
            case "reasoning.text":
                return detail["text"] as? String
            default:
                return nil
            }
        }.filter { !$0.isEmpty }
    }

    private static func cacheWriteTokens(in usage: [String: Any], lifetime: String? = nil) -> Int? {
        let details = (usage["input_tokens_details"] as? [String: Any])
            ?? (usage["prompt_tokens_details"] as? [String: Any])
        if let lifetime {
            return integerValue((details?["cache_write_tokens_details"] as? [String: Any])?[lifetime])
        }
        return integerValue(details?["cache_write_tokens"])
    }

    private static func cachedPromptTokens(in usage: [String: Any]) -> Int? {
        let details = (usage["prompt_tokens_details"] as? [String: Any])
            ?? (usage["input_tokens_details"] as? [String: Any])
        return integerValue(details?["cached_tokens"])
            ?? integerValue(usage["cache_read_input_tokens"])
            ?? integerValue(usage["cachedContentTokenCount"])
    }

    private static func integerValue(_ value: Any?) -> Int? {
        if let value = value as? Int { return value }
        if let value = value as? NSNumber { return value.intValue }
        if let value = value as? String { return Int(value) }
        return nil
    }

    private static func jsonValue(at path: String, in root: Any) -> Any? {
        path.split(separator: ".").reduce(Optional(root)) { current, component in
            guard let current else { return nil }
            if let dictionary = current as? [String: Any] {
                return dictionary[String(component)]
            }
            if let array = current as? [Any], let index = Int(component), array.indices.contains(index) {
                return array[index]
            }
            return nil
        }
    }

    private static func numericValue(_ value: Any?) -> Double? {
        if let number = value as? NSNumber { return number.doubleValue }
        if let string = value as? String { return Double(string) }
        return nil
    }

    private static func formatDecimal(_ value: Double) -> String {
        value.formatted(.number.precision(.fractionLength(0...4)))
    }

    private static func applyCustomHeaders(
        _ provider: ProviderConfiguration,
        modelID: String? = nil,
        to request: inout URLRequest
    ) {
        let modelFields = modelID.flatMap { id in
            provider.models.first(where: { $0.id == id })?.customHeaders
        } ?? []
        for field in provider.customHeaders + modelFields {
            let name = field.name.trimmingCharacters(in: .whitespacesAndNewlines)
            let value = field.value.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty, !value.isEmpty else { continue }
            request.setValue(value, forHTTPHeaderField: name)
        }
    }

    private static func mergeCustomBody(
        _ provider: ProviderConfiguration,
        modelID: String? = nil,
        into body: inout [String: Any]
    ) {
        let modelFields = modelID.flatMap { id in
            provider.models.first(where: { $0.id == id })?.customBody
        } ?? []
        for field in provider.customBody + modelFields {
            let key = field.name.trimmingCharacters(in: .whitespaces)
            guard !key.isEmpty else { continue }
            if let data = field.value.data(using: .utf8),
               let parsed = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) {
                body[key] = parsed
            } else {
                body[key] = field.value
            }
        }
    }

    private static func endpoint(baseURL: String, path: String) -> URL? {
        let base = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let suffix = path.hasPrefix("/") ? path : "/\(path)"
        return URL(string: base + suffix)
    }

    private static func validate(_ response: URLResponse, body: Data? = nil) throws {
        guard let http = response as? HTTPURLResponse else {
            throw AIChatServiceError.invalidResponse
        }
        guard (200...299).contains(http.statusCode) else {
            if let error = OpenAIRequestPolicy.cacheRejection(status: http.statusCode, data: body) { throw error }
            throw AIChatServiceError.httpStatus(http.statusCode, responseDetail(from: body))
        }
    }

    private static func validateStreamingResponse(
        _ response: URLResponse,
        bytes: URLSession.AsyncBytes
    ) async throws {
        guard let http = response as? HTTPURLResponse else {
            throw AIChatServiceError.invalidResponse
        }
        guard (200...299).contains(http.statusCode) else {
            var body = ""
            for try await line in bytes.lines {
                if !body.isEmpty { body += "\n" }
                body += line
                if body.count >= 2_000 { break }
            }
            if let error = OpenAIRequestPolicy.cacheRejection(status: http.statusCode, data: body.data(using: .utf8)) { throw error }
            throw AIChatServiceError.httpStatus(http.statusCode, responseDetail(from: body))
        }
    }

    private static func responseDetail(from data: Data?) -> String? {
        guard let data, !data.isEmpty else { return nil }
        return responseDetail(from: String(data: data, encoding: .utf8))
    }

    private static func responseDetail(from text: String?) -> String? {
        guard let text else { return nil }
        let cleaned = text
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "\n", with: " ")
        guard !cleaned.isEmpty else { return nil }
        return String(cleaned.prefix(500))
    }

    private static func tryResult<T>(_ operation: () throws -> T) -> Result<T, Error> {
        Result { try operation() }
    }
}

@MainActor
final class OCRService {
    static let shared = OCRService()
    typealias Recognizer = @Sendable (ChatRequestImage, ProviderConfiguration, String, String) async throws -> String
    private let recognizer: Recognizer
    private var cache: [String: String] = [:]
    private var order: [String] = []
    private var cachedBytes = 0
    private var cacheEpoch = 0
    private var busy = false
    private var waiters: [(UUID, CheckedContinuation<Void, Error>)] = []

    init(recognizer: @escaping Recognizer = OCRService.recognize) { self.recognizer = recognizer }

    func text(for attachments: [MessageAttachment], provider: ProviderConfiguration, modelID: String, prompt: String) async throws -> String {
        var parts: [String] = []
        for attachment in attachments {
            try Task.checkCancellation()
            do {
                let source = try await DocumentAttachmentReader.shared.imageSourceKey(attachment)
                let value = try await text(source: source, provider: provider, modelID: modelID, prompt: prompt) {
                    try await DocumentAttachmentReader.shared.image(attachment)
                }
                parts.append("[\(attachment.fileName ?? "Image")]\n\(value)")
            } catch is CancellationError { throw CancellationError() }
            catch { throw DocumentReadError.detail("\(attachment.fileName ?? "Image"): \(error.localizedDescription)") }
        }
        return parts.joined(separator: "\n\n")
    }

    func text(image: ChatRequestImage, provider: ProviderConfiguration, modelID: String, prompt: String) async throws -> String {
        try Task.checkCancellation()
        let key = try await DocumentAttachmentReader.shared.ocrCacheKey(image: image, provider: provider, modelID: modelID, prompt: prompt)
        return try await recognizeCached(key: key, provider: provider, modelID: modelID, prompt: prompt) { image }
    }

    func text(source: String, provider: ProviderConfiguration, modelID: String, prompt: String,
              loadImage: @escaping @Sendable () async throws -> ChatRequestImage) async throws -> String {
        let key = try await DocumentAttachmentReader.shared.ocrCacheKey(source: source, provider: provider, modelID: modelID, prompt: prompt)
        return try await recognizeCached(key: key, provider: provider, modelID: modelID, prompt: prompt, loadImage: loadImage)
    }

    private func recognizeCached(key: String, provider: ProviderConfiguration, modelID: String, prompt: String,
                                 loadImage: @escaping @Sendable () async throws -> ChatRequestImage) async throws -> String {
        try Task.checkCancellation()
        if let value = cache[key] { return value }
        // FIFO admission also lets a duplicate queued request see the completed cache.
        try await acquire()
        defer { release() }
        try Task.checkCancellation()
        if let value = cache[key] { return value }
        let epoch = cacheEpoch
        let image = try await loadImage()
        let output = try await recognizer(image, provider, modelID, prompt).trimmingCharacters(in: .whitespacesAndNewlines)
        try Task.checkCancellation()
        guard !output.isEmpty else { throw DocumentReadError.detail(ErrorLocalization.lookup("OCR 没有返回识别内容，请重试。")) }
        if epoch == cacheEpoch {
            cache[key] = output
            order.append(key)
            cachedBytes += output.utf8.count
            while order.count > 48 || cachedBytes > 2 * 1024 * 1024 {
                if let removed = cache.removeValue(forKey: order.removeFirst()) { cachedBytes -= removed.utf8.count }
            }
        }
        return output
    }

    func clearCache() {
        cacheEpoch &+= 1
        cache.removeAll(); order.removeAll(); cachedBytes = 0
    }

    private func acquire() async throws {
        try Task.checkCancellation()
        if !busy { busy = true; return }
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                waiters.append((id, continuation))
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                guard let self, let index = self.waiters.firstIndex(where: { $0.0 == id }) else { return }
                self.waiters.remove(at: index).1.resume(throwing: CancellationError())
            }
        }
    }
    private func release() {
        if waiters.isEmpty { busy = false }
        else { waiters.removeFirst().1.resume() }
    }

    private nonisolated static func recognize(image: ChatRequestImage, provider: ProviderConfiguration, modelID: String, prompt: String) async throws -> String {
        guard !AIChatService.usesOpenRouterImageAPI(provider: provider, modelID: modelID) else {
            throw AIChatServiceError.textOutputUnsupported
        }
        var result = ""
        for try await event in AIChatService.streamReply(
            provider: provider, modelID: modelID,
            messages: [ChatRequestMessage(role: "user", content: "Process the attached image using the recognition instructions. Return the result without introductory remarks.", images: [image])],
            options: ChatRequestOptions(systemPrompt: prompt, temperature: 0)
        ) {
            try Task.checkCancellation()
            if case .text(let chunk) = event { result += chunk }
        }
        try Task.checkCancellation()
        return result
    }
}

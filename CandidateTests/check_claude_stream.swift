// Run with check_mistral_compatibility.py --harness CandidateTests/check_claude_stream.swift --output <scratch>
// Uses the shared transport compiler and URLProtocol fixtures only. No credentials or live calls.
import Foundation

final class ClaudeFixture: URLProtocol {
    static let host = "claude-stream.invalid"
    override class func canInit(with request: URLRequest) -> Bool { request.url?.host == host }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        let url = request.url!
        let scenario = url.pathComponents[1]
        let status = scenario == "http" ? 529 : 200
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": status == 200 ? "text/event-stream" : "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        func emit(_ payload: String) {
            client?.urlProtocol(self, didLoad: Data(payload.utf8))
        }
        func event(_ type: String, _ json: String) {
            emit("event: \(type)\r\ndata: \(json)\r\n\r\n")
        }
        func delta(_ value: String) {
            event("content_block_delta", #"{"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"\#(value)"}}"#)
        }
        let overloaded = #"{"type":"error","error":{"type":"overloaded_error","message":"Overloaded"}}"#
        if scenario.hasPrefix("chat-") {
            emit("\u{FEFF}: first line\n")
            emit("data: {\"choices\":[{\"delta\":{\"content\":\"前半句\"}}]}\n\n")
            if scenario == "chat-multi" {
                emit("data: {\"choices\":[\rdata: {\"delta\":{\"content\":\"后半句\"}}]}\r\rdata: [DONE]\r\r")
            }
        } else if scenario == "bare" {
            delta("前半句")
        } else if scenario == "bare-done" {
            delta("前半句")
            emit("data: [DONE]\n\n")
        } else if scenario == "bom" {
            emit("\u{FEFF}data: {\"type\":\"content_block_delta\",\"delta\":{\"type\":\"text_delta\",\"text\":\"前半句\"}}\r\r")
            event("message_stop", #"{"type":"message_stop"}"#)
        } else if scenario == "fragmented" {
            let text = "event: content_block_delta\r\ndata: {\"type\":\"content_block_delta\",\r\ndata: \"delta\":{\"type\":\"text_delta\",\"text\":\"前半句\"}}\r\n\r\ndata: {\"type\":\"message_stop\"}\r\n\r\n"
            for byte in text.utf8 { client?.urlProtocol(self, didLoad: Data([byte])) }
        } else if status != 200 {
            emit(overloaded)
        } else if scenario == "router" {
            emit("data: {\"choices\":[{\"delta\":{\"content\":\"前半句\"}}]}\n\n")
            emit("data: {\"error\":{\"message\":\"Overloaded\"}}\n\ndata: [DONE]\n\n")
        } else if scenario == "early" {
            event("error", overloaded)
        } else {
            event("message_start", #"{"type":"message_start","message":{"usage":{"input_tokens":8,"output_tokens":0}}}"#)
            event("ping", #"{"type":"ping"}"#)
            event("future", #"{"type":"future"}"#)
            if scenario == "thinking" || scenario == "normal" {
                event("content_block_delta", #"{"type":"content_block_delta","index":0,"delta":{"type":"thinking_delta","thinking":"想法"}}"#)
            }
            if scenario != "thinking" { delta("前半句") }
            switch scenario {
            case "silent":
                break
            case "multi":
                emit("event: content_block_delta\r\ndata: {\"type\":\"content_block_delta\",\r\ndata: \"delta\":{\"type\":\"text_delta\",\"text\":\"后半句\"}}\r\n\r\n")
                event("message_stop", #"{"type":"message_stop"}"#)
            case "proxy":
                event("message_delta", #"{"type":"message_delta","delta":{"stop_reason":"end_turn"}}"#)
            case "gateway":
                emit("data: [DONE]\n\n")
            case "undelimited":
                emit("data: {\"type\":\"content_block_delta\",\"delta\":{\"type\":\"text_delta\",\"text\":\"后半句\"}}\ndata: {\"type\":\"message_stop\"}\n")
            case "transport":
                client?.urlProtocol(self, didFailWithError: URLError(.networkConnectionLost))
                return
            case "split-brace":
                emit("event: content_block_delta\ndata: {\"delta\":{\"type\":\"text_delta\",\"text\":\"后半句\"}\n: ping\ndata: ,\"type\":\"content_block_delta\"}\n\n")
                event("message_stop", #"{"type":"message_stop"}"#)
            case "multi-error":
                emit("event: error\ndata: {\"type\":\"error\",\ndata: \"error\":{\"message\":\"Overloaded\"}}\n\n")
            case "event-error":
                emit("event: error\ndata: {\"error\":{\"message\":\"Overloaded\"}}\n\n")
            case "incomplete":
                emit("data: {\"type\":\"content_block_delta\",\n")
            case "separate":
                emit("data: {\"type\":\"content_block_delta\",\n\ndata: \"delta\":{\"type\":\"text_delta\",\"text\":\"跨事件拼接\"}}\n\n")
                event("message_stop", #"{"type":"message_stop"}"#)
            case "tool-no-stop","tool-done","tool-end","tool-no-block-end":
                event("content_block_start", #"{"type":"content_block_start","index":1,"content_block":{"type":"tool_use","id":"t1","name":"math","input":{}}}"#)
                event("content_block_delta", #"{"type":"content_block_delta","index":1,"delta":{"type":"input_json_delta","partial_json":"{\"x\":1}"}}"#)
                if scenario != "tool-no-block-end" {
                    event("content_block_stop", #"{"type":"content_block_stop","index":1}"#)
                }
                event("message_delta", #"{"type":"message_delta","delta":{"stop_reason":"tool_use"}}"#)
                if scenario == "tool-done" {emit("data: [DONE]\n\n")}
                if scenario == "tool-end" || scenario == "tool-no-block-end" {
                    event("message_stop", #"{"type":"message_stop"}"#)
                }
            case "empty-reason":
                event("message_delta", #"{"type":"message_delta","delta":{"stop_reason":""}}"#)
            case "proxy-usage":
                event("message_delta", #"{"type":"message_delta","usage":{"output_tokens":2}}"#)
            case "normal":
                delta("后半句")
                event("message_delta", #"{"type":"message_delta","usage":{"output_tokens":4}}"#)
                event("message_stop", #"{"type":"message_stop"}"#)
            case "fallback":
                event("error", #"{"type":"error","error":{"type":"api_error"}}"#)
            case "blank":
                event("error", #"{"type":"error","error":{"message":"  \n "}}"#)
            case "cancel":
                return // the client stops after observing the first chunk
            default:
                event("error", overloaded)
                if scenario == "late" { delta("不应出现") }
            }
        }
        client?.urlProtocolDidFinishLoading(self)
    }
}

@main struct ClaudeStreamChecks {
    static func main() async throws {
        URLProtocol.registerClass(ClaudeFixture.self)
        defer { URLProtocol.unregisterClass(ClaudeFixture.self) }
        var cases: [[String:Any]] = []
        let input = [ChatRequestMessage(role: "user", content: "test")]
        let regular = ["normal","partial","early","thinking","fallback","blank","late","http",
                       "silent","multi","proxy","gateway","undelimited","transport","split-brace",
                       "multi-error","event-error","incomplete","separate","empty-reason",
                       "proxy-usage","bare","bare-done","bom","fragmented"]
        for route in ["plain", "tools", "search", "router"] {
            let inputCases = route == "router" ? ["router","chat-multi","chat-eof"] :
                regular + (route == "search" ? ["tool-no-stop","tool-done","tool-no-block-end","tool-end"] : [])
            for scenario in inputCases {
                var p = ProviderConfiguration.new(type: route == "router" ? .openAI : .claude)
                p.apiKey = "fixture"
                p.baseURL = "https://\(ClaudeFixture.host)/\(scenario)"
                p.chatPath = "/chat/completions"
                let id = "anthropic/claude-haiku-4.5"
                let options = ChatRequestOptions(builtInSearch: route == "search")
                let stream = route == "tools"
                  ? AIChatService.streamReplyWithTools(provider:p, modelID:id, messages:input, options:options, toolHandler:{ _,_,_ in fatalError("unexpected tool execution") })
                  : AIChatService.streamReply(provider:p, modelID:id, messages:input, options:options)
                var answer = "", thought = "", failure = "", usage: [Int] = [], calls = 0
                do {
                    for try await part in stream {
                        switch part {
                        case .text(let s): answer += s
                        case .toolCalls(let values): calls += values.count
                        case .reasoning(let s): thought += s
                        case .usage(let u): usage.append(u.completionTokens ?? -1)
                        default: break
                        }
                    }
                } catch AIChatServiceError.providerStreamError(let reason) {
                    failure = reason
                } catch AIChatServiceError.httpStatus(let code, _) {
                    failure = "HTTP \(code)"
                } catch AIChatServiceError.incompleteToolCall { failure = "tool incomplete" }
                  catch AIChatServiceError.invalidResponse { failure = "invalid data" }
                  catch let error as URLError where error.code == .networkConnectionLost { failure = "network" }
                  catch { failure = "unexpected failure" }
                let expected: String
                switch scenario {
                case "normal","multi","split-brace","proxy","gateway","bare-done","undelimited",
                     "chat-multi","chat-eof","tool-end","bom","fragmented": expected = ""
                // Compatible relays can close a normal text stream without a stop event.
                case "silent","empty-reason","proxy-usage","bare": expected = ""
                case "transport": expected = "network"
                case "incomplete","separate": expected = "invalid data"
                case "tool-no-stop","tool-no-block-end","tool-done": expected = "tool incomplete"
                case "http": expected = "HTTP 529"
                case "blank","fallback": expected = "服务商中断了回复"
                default: expected = "Overloaded"
                }
                let text = ["normal","multi","split-brace","undelimited","chat-multi"].contains(scenario) ? "前半句后半句" : (["early","thinking","http"].contains(scenario) ? "" : "前半句")
                let reasoning = ["normal","thinking"].contains(scenario) ? "想法" : ""
                let ok = (answer == text || (scenario == "transport" && answer.isEmpty))
                    && thought == reasoning && failure == expected && (scenario != "normal" || usage == [0,4])
                    && calls == (scenario == "tool-end" ? 1 : 0)
                cases.append(["route":route,"input":scenario,"answer":answer,"reason":failure,"thought":thought,"usage":usage,"passed":ok,"calls":calls])
                if !ok { print("FAIL",route,scenario,answer,thought,failure.debugDescription) }
            }
        }
        let passed = cases.filter { $0["passed"] as? Bool == true }.count
        let report: [String:Any] = ["passed":passed,"total":cases.count,"cases":cases]
        try JSONSerialization.data(withJSONObject:report, options:[.prettyPrinted,.sortedKeys])
            .write(to:URL(fileURLWithPath: CommandLine.arguments[1]))
        print("Claude stream fixtures \(passed)/\(cases.count)")
        if passed != cases.count { exit(1) }
    }
}

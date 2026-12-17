"""Exercise the production chat request builder and timeout overrides without a network."""
from pathlib import Path
import subprocess

root = Path(__file__).resolve().parents[1] / "Mocca"
service = (root / "AIChatService.swift").read_text()
model = (root / "AppModel.swift").read_text()


def section(start, end):
    i = service.index(start)
    return service[i:service.index(end, i)]


# Only interactive replies opt in. Model listing, OCR, titles and summaries
# also use this service, sometimes with a session ID of their own.
assert model.count("idleTimeout:") == 1
options = model.split("let requestOptions = ChatRequestOptions(", 1)[1].split("\n        )", 1)[0]
assert "idleTimeout: 180" in options
for route in ("openAIStream", "openAIResponsesStream", "claudeStream", "googleStream",
              "openAIStreamWithTools", "claudeStreamWithTools", "googleStreamWithTools",
              "mistralConversationsStream"):
    marker = "private static func " + route + "("
    if route == "mistralConversationsStream" and marker not in service:
        continue
    assert "options.makeStreamRequest(url: url)" in section(marker, "\n    }"), route

swift = """
import Foundation
struct ProviderConfiguration {
    static let defaultAssistantOutputTokenMaximum = 256000
    var isOpenRouter: Bool
}
struct ChatRequestMessage { var images: [Int] }
""" + section("struct ChatRequestOptions:", "\n}") + """
}
enum Test {
""" + section("    private static let openRouterMultiImageRequestTimeout:",
              "    private static func userFacingStreamError") + """
    static func run() {
        let url = URL(string: "https://example.invalid/")!
        let helper = ChatRequestOptions(sessionID: "summary").makeStreamRequest(url: url)
        precondition(helper.timeoutInterval == URLRequest(url: url).timeoutInterval)
        let options = ChatRequestOptions(tools: [["type": "function"]], idleTimeout: 180)
        var nextRound = options
        nextRound.tools = nil
        for settings in [options, nextRound] {
            var request = settings.makeStreamRequest(url: url)
            precondition(request.httpMethod == "POST")
            precondition(request.value(forHTTPHeaderField: "Accept") == "text/event-stream")
            precondition(request.value(forHTTPHeaderField: "Content-Type") == "application/json")
            let one = ChatRequestMessage(images: [1])
            let router = ProviderConfiguration(isOpenRouter: true)
            applyOpenRouterMultiImageRequestTimeout(provider: router, messages: [one], to: &request)
            precondition(request.timeoutInterval == 180)
            applyOpenRouterMultiImageRequestTimeout(provider: router, messages: [one, one], to: &request)
            precondition(request.timeoutInterval == 300)
            request.timeoutInterval = 900
            applyOpenRouterMultiImageRequestTimeout(provider: router, messages: [one, one], to: &request)
            precondition(request.timeoutInterval == 900)
        }
    }
}
Test.run()
print("PASS chat idle timeout, tool follow-ups, default and longer requests")
"""
subprocess.run(["xcrun", "swift", "-"], input=swift, text=True, check=True)

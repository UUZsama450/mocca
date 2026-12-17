"""Check the production post-Markdown renderer and cache using macOS Foundation.
Run with python3 CandidateTests/check_native_citation_rendering.py. The pill's
drawing is stubbed with a named link, leaving marker resolution observable.
"""
import subprocess
import tempfile
from pathlib import Path

source = Path(__file__).resolve().parents[1] / "Mocca"
markdown = (source / "MessageMarkdownView.swift").read_text()


def excerpt(start, end):
    i = markdown.index(start)
    return markdown[i:markdown.index(end, i)]


host = r'''
import AppKit
enum ErrorLocalization {
    static func lookup(_ value: String) -> String { value }
}
struct ToolEvent { var resultText: String? }
struct ChatMessage {
    enum Role { case user, assistant }
    var id = UUID()
    var role: Role
    var toolEvents: [ToolEvent] = []
    var nativeSearch: NativeSearchSummary?
}
private enum CitationPillRenderer {
    static func attributedString(for source: MessageCitationSource, favicon: NSImage?) -> NSAttributedString {
        NSAttributedString(string: "{pill}", attributes: [.link: source.url])
    }
}
'''
host += excerpt("struct MessageCitationSource:", "@MainActor\nprivate final class CitationFaviconLoader")
host += excerpt("private enum NativeCitationRenderer", "private struct CitationMarkupToken")
host += r'''
@main struct Checks {
    @MainActor static func main() throws {
        var count = 0
        func check(_ ok: Bool, _ description: String) {
            count += 1
            precondition(ok, description)
        }

        let url = URL(string:"https://example.org/Primary?a=1")!
        let second = URL(string:"https://example.org/primary?a=1")!
        let source = MessageCitationSource(index: 1, providerID: "native", title: "Example page",
                                           url: url, nativeReferenceIDs: ["r129", "search-result://v4"], isNativeCitation: true)
        let alt = MessageCitationSource(index: 2, providerID: "other", title: "Different page",
                                        url: second, nativeReferenceIDs: ["r129"], isNativeCitation: false)
        func render(_ markdown: String, _ sources: [MessageCitationSource]? = nil) throws -> NSMutableAttributedString {
            let value = try AttributedString(markdown: markdown, options:.init(interpretedSyntax:.inlineOnlyPreservingWhitespace))
            let text = NSMutableAttributedString(attributedString: NSAttributedString(value))
            NativeCitationRenderer.apply(to: text, markdown: markdown, sources: sources ?? [source])
            return text
        }
        let body = "🫧 **内容**。([example.org](\(url)))"
        let rendered = try render(body)
        check(rendered.string == "🫧 内容。{pill}", "domain and its parentheses")
        check(rendered.attribute(.link, at:rendered.length-1, effectiveRange:nil) as? URL == url, "same URL")
        check(try render("[example.org](\(second))").string == "example.org", "preserve path case")
        check(try render("[example.org](\(second))", [alt]).string == "example.org", "uncited page")
        check(try render("[自定义](\(url))").string == "自定义", "custom label unchanged")
        check(try render("[example.org](\(url))", []).string == "example.org", "ordinary link in another message")
        check(try render("𠮷🙂[r129]").string == "𠮷🙂{pill}", "UTF-16 ranges")
        check(try render("[r129]", [source,alt]).string == "[r129]", "ambiguous ID")
        check(try render("[1]、[2]、[12]").string == "[1]、[2]、[12]", "ordinary numeric references")
        let tick = String(UnicodeScalar(96))
        check(try render(tick+"[r129]"+tick+" 和 [r129]").string == "[r129] 和 {pill}", "literal code")
        check(try render("[r129](https://other.example)").string == "r129", "explicit Markdown link")
        check(try render("\\[r129]").string == "[r129]", "escaped brackets")
        let mapped = try render("[资料](search-result://v4)")
        check(mapped.string == "资料" && mapped.attribute(.link, at:0, effectiveRange:nil) as? URL == url, "provider ID link")
        var summary = NativeSearchSummary(phase: .completed)
        summary.add(NativeSearchSource(["url":url.absoluteString,"title":"one"],cited:true)!)
        let cache = MessageCitationPreparationCache()
        let chat = UUID()
        var first = ChatMessage(role:.assistant,nativeSearch:summary)
        let secondReply = ChatMessage(role:.assistant)
        let followup = ChatMessage(role:.user)
        let before = cache.sourcesByMessageID(conversationID:chat,from:[first,followup,secondReply],retentionTurns:-1)
        check(before[first.id]?.count == 1 && before[secondReply.id] == nil, "no spill into retained client sources")
        first.nativeSearch = nil
        check(cache.sourcesByMessageID(conversationID:chat,from:[first,followup,secondReply],retentionTurns:-1).isEmpty, "edit invalidates local sources")
        first.nativeSearch = summary
        first.toolEvents = [ToolEvent(resultText:#"{"items":[{"index":1,"id":"one","url":"https://other.example"}]}"#)]
        let after = cache.sourcesByMessageID(conversationID:chat,from:[first,followup,secondReply],retentionTurns:1)
        check(after[first.id]?.count == 2 && after[secondReply.id]?.count == 1 &&
              after[secondReply.id]?.first?.url.host=="other.example","client retention remains independent")
        print("PASS: \(count) native citation display checks")
    }
}
'''
with tempfile.TemporaryDirectory(prefix="mocca-native-search-") as tmp:
    program = Path(tmp) / "Render.swift"
    program.write_text(host)
    binary = program.with_suffix("")
    subprocess.run(["xcrun","swiftc","-parse-as-library",source/"NativeWebSearch.swift",program,"-o",binary],check=True)
    subprocess.run([binary],check=True)

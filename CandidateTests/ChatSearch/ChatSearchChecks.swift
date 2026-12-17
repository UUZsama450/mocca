import Foundation

struct Conversation: Sendable {
  static let defaultTitle = "新聊天"
  let id = UUID()
  var title = "会话"
  var assistantID: String? = "A"
  var groupAssistantIDs: [String] = []
  var createdAt = Date()
  var updatedAt = Date()
  var versionSelections: [String: Int] = [:]
}
struct ChatMessage: Sendable {
  enum Role: Sendable { case user, assistant, system, tool }
  var id = UUID()
  var role: Role = .assistant
  var text = ""
  var groupID: String? = "A"
  var versionGroupID: String?
  var version = 0
  var createdAt = Date()
  var isPendingUserSend: Bool?
  var versionGroupKey: String { versionGroupID ?? id.uuidString }
  var textForReading: String {
    if role == .assistant && text.utf8.contains(123) { precondition(!text.contains("{{color:")) }
    return text
  }
}

typealias S = ConversationContentSearch
typealias Snapshot = ConversationContentSearchSnapshot
func find(_ s: Snapshot, _ text: String, _ filter: S.Filter = .init(), _ type: S.Kind = .all)
  async throws -> S.Results
{
  try await S.search(
    s, request: .init(query: text, kind: type, filter: filter), assistantIDs: ["A", "B"],
    defaultTitle: "New")
}

@main enum ChatSearchChecks {
  static func main() async throws {
    var a = Conversation(title: "动画 A")
    let b = Conversation(title: "动画 B", assistantID: "B")
    let g = Conversation(title: "工作室", groupAssistantIDs: ["A", "B"])
    a.versionSelections["branch"] = 0
    let m = [
      ChatMessage(role: .user, text: "动画 1"), ChatMessage(text: "动画 2", versionGroupID: "branch"),
      ChatMessage(text: "隐藏", versionGroupID: "branch", version: 1), ChatMessage(text: "动画 3"),
      ChatMessage(role: .system, text: "动画 4"),
      ChatMessage(role: .user, text: "隐藏", isPendingUserSend: true),
    ]
    let g1 = ChatMessage(text: "动画 5", groupID: "B")
    let snap = Snapshot(
      conversations: [a, b, g],
      messagesByConversation: [
        a.id: m, b.id: [ChatMessage(text: "café")],
        g.id: [g1, ChatMessage(text: "动画 6", groupID: nil)],
      ])
    func verify(_ result: Bool, _ label: String) {
      precondition(result, label)
      print("PASS", label)
    }
    let all = try await find(snap, "动画")
    verify(
      all.count == 3 && all.groups.count == 1 && all.titles == 2 && all.messages == 5,
      "grouped counts")
    verify(
      all.singles.first { $0.id == a.id }?.hits.map(\.id) == [m[3].id, m[1].id, m[0].id],
      "order and exact targets")
    verify(try await find(snap, "隐藏").messages == 0, "hidden version and pending user")
    verify(try await find(snap, "CAFE").messages == 1, "case + diacritic")
    verify(try await find(snap, "动画", .init(field: .title)).count == 2, "title only")
    verify(try await find(snap, "动画", .init(field: .body), .single).count == 1, "body only")
    verify(try await find(snap, "动画", .init(author: .me)).messages == 1, "user only")
    verify(try await find(snap, "动画", .init(author: .assistants)).messages == 4, "assistant only")
    verify(
      try await find(snap, "动画", .init(assistantID: "B"), .single).count == 1, "assistant filter")
    verify(
      try await find(snap, "动画", .init(author: .member("B"), groupID: g.id), .group).groups.first?
        .hits.first?.id == g1.id, "group member")
    verify(
      try await find(snap, "动画", .init(author: .member("A")), .group).messages == 0,
      "unknown group author")
    verify(try await find(snap, "").messages == 0, "empty query")
    let id = UUID()
    let v = [
      ChatMessage(id: id, text: "alpha", versionGroupID: nil),
      ChatMessage(text: "beta", versionGroupID: id.uuidString, version: 1),
    ]
    let edge = Snapshot(conversations: [a], messagesByConversation: [a.id: v])
    verify(try await find(edge, "alpha").messages == 0, "legacy branch parent")
    verify(try await find(edge, "beta").messages == 1, "legacy branch fallback")
    let long = String(repeating: "🏕️🚴🏻‍♀️", count: 12000) + "中文标记"
    let shot = try await find(
      Snapshot(conversations: [b], messagesByConversation: [b.id: [ChatMessage(text: long)]]),
      "中文标记")
    verify(
      shot.singles[0].hits[0].excerpt.text.hasSuffix("中文标记")
        && shot.singles[0].hits[0].excerpt.text.count < 100, "long grapheme-safe excerpt")
    for text in ["⚡💗\n\n宝宝来啦！", "第一段\r\n\r\n爬起来啦 🐱", "彩虹🌈\u{2028}\u{2029}找到啦", "🎁\n\n\n\n啦", String(repeating: "🥳", count: 50) + "啦啦啦"] {
      let result = try await find(
        Snapshot(conversations: [a], messagesByConversation: [a.id: [ChatMessage(text: text)]]), "啦")
      let hit = result.singles[0].hits[0]
      let preview = hit.excerpt
      verify(hit.text == text && preview.keyword == "啦" && preview.text.prefix(10).contains("啦")
        && !preview.text.contains(where: { $0.isNewline }), "visible keyword without changing original")
    }
    let multiline = "开头\n\n一\t二\n末尾"
    let multi = try await find(
      Snapshot(conversations: [a], messagesByConversation: [a.id: [ChatMessage(text: multiline)]]), "一\t二")
    let preview = multi.singles[0].hits[0].excerpt
    verify(preview.keyword == "一 二" && preview.text == "开头 一 二 末尾", "normalize result and highlight together")
    let folded = try await find(snap, "CAFE")
    verify(folded.singles[0].hits[0].excerpt.keyword == "café", "accented keyword taken from original match")
    let title = String(repeating: "项目", count: 100) + "啦"
    let titles = try await find(Snapshot(conversations: [Conversation(title: title)], messagesByConversation: [:]), "啦")
    let row = titles.singles[0]
    verify(S.Excerpt(row.title, match: row.titleMatch!, before: 3).text.hasSuffix("啦"), "long title keyword")
    let huge = String(repeating: "好", count: 5000)
    let limited = S.Excerpt(huge, match: huge.startIndex..<huge.endIndex)
    verify(limited.keyword.count == 80 && limited.text == limited.keyword + "…", "preview cost bounded on large matches")
  }
}

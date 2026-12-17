"""Compile the app's planner and token estimator in a local, network-free Swift host."""
from pathlib import Path
import subprocess, tempfile

root = Path(__file__).resolve().parents[1] / "Mocca"
mem = (root / "RecentMemory.swift").read_text()
estimator = mem[mem.index("enum RecentMemoryTokenEstimator {"):mem.index("enum RecentMemorySourceIDRedactor {")]
rows = (root/"ConversationStore.swift").read_text()
batch = rows[rows.index("    func continuesUserBatch("):rows.index("    var isStreaming: Bool")]
host = r'''
import Foundation
struct ChatMessage {
    enum Role: String { case user, assistant, tool, system }
    enum Status { case complete, interrupted }
    var role: Role
    var text: String
    var userSendBatchID: UUID?
    var groupID: String?
    var status: Status = .complete
    var attachments: [String] = []
''' + batch + r'''
}
func make(_ source: [ChatMessage], previous: String = "", limit: Int? = nil) -> ContextCompressionInput {
    ContextCompressionInput(messages:source, previousSummary:previous, modelName:"fixture",
        historyLimit:limit, speakers:["member":"A"])
}
func manual(_ count: Int) -> CompressionRetention {
    .init(automatic:false, manualCount:count)
}
let auto = CompressionRetention()
let quarterMillion = (0..<100).map { n in
    ChatMessage(role: n.isMultiple(of: 2) ? .user : .assistant,
                text:String(repeating:"字",count:2500))
}
let example = make(quarterMillion,limit:64)
let plan = example.plan(auto)
precondition(plan.covered == 88 && plan.retained == 12)
precondition(plan.retainedTokens == 30_000 && plan.summaryTarget == 6_000)
print("250,000 CJK estimate: \(plan.covered) messages summarized, \(plan.retained) retained, input ~\(plan.estimatedInput), tail \(plan.retainedTokens), summary target \(plan.summaryTarget)")
let previous = String(repeating:"旧",count:25000) + "END-OLD"
let item = make(quarterMillion,previous:previous)
let prompt = try item.prompt(for:item.plan(manual(12)))
let json = try JSONSerialization.jsonObject(with: Data(prompt.split(separator:"\n").last!.utf8)) as! [String:Any]
precondition(json["previousSummary"] as? String == previous)
let history = json["history"] as! [[String:Any]]
precondition(history.count == 88 && history.allSatisfy { ($0["text"] as! String).count == 2500 })
print("No 15,000- or 30,000-character slice, even with an existing summary")
let b = UUID()
let rows:[ChatMessage] = [
    .init(role:.user,text:"one"),.init(role:.assistant,text:"one answer"),
    .init(role:.user,text:"two",userSendBatchID:b),.init(role:.user,text:"more",userSendBatchID:b),
    .init(role:.assistant,text:"group answer",groupID:"member"),
    .init(role:.tool,text:"secret tool data"),
    .init(role:.assistant,text:"unfinished",status:.interrupted),
    .init(role:.user,text:"three"),.init(role:.assistant,text:"third answer")
]
let sample = make(rows)
precondition(sample.plan(manual(0)).retained == 0)
precondition(sample.plan(manual(1)).retained == 2)
for n in 3...7 {precondition(sample.plan(manual(n)).retained == 7)}
precondition(!sample.plan(manual(Int.max)).hasText)
precondition(sample.messages[4].speaker == "A" && sample.messages[6].incomplete == true)
let payload = try sample.prompt(for:sample.plan(manual(0)))
precondition(!payload.contains("secret tool data"))
precondition(!make([]).plan(auto).hasText)
precondition(!make(Array(rows.prefix(2))).plan(auto).hasText)
precondition(make(quarterMillion,limit:6).plan(auto).retained == 4)
print("Zero, oversized, empty, short, batch, group, tool and history-limit cases passed")
for n in 1...100 {
    let input = make(Array(quarterMillion.prefix(n)))
    for keep in 0...n+1 {
        let p = input.plan(manual(keep))
        precondition(p.covered + p.retained == n)
        precondition(p.retained >= min(n,keep))
        precondition(p.covered == n || p.covered.isMultiple(of:2))
        precondition(keep == 0 || p.retained <= keep+1)
    }
}
print("5,250 manual boundaries passed")
'''
with tempfile.TemporaryDirectory() as folder:
    main = Path(folder)/"main.swift"
    main.write_text(host+"\n"+estimator)
    exe = Path(folder)/"check"
    subprocess.run(["xcrun","swiftc","-swift-version","6",str(root/"ContextCompression.swift"),str(main),"-o",str(exe)],check=True)
    subprocess.run([str(exe)],check=True)

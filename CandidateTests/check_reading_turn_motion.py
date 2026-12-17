"""Exercise keyboard, reading placement and measurement policies on a small host."""
from pathlib import Path
from subprocess import run
from tempfile import TemporaryDirectory

source = (Path(__file__).resolve().parents[1] / "Mocca/NativeChatTranscript.swift").read_text()


def section(start, end):
    i = source.index(start)
    return source[i:source.index(end, i)]


admission = section("        if next.configuration.viewportInsets.bottom < input.configuration.viewportInsets.bottom,",
                    "        if batchID != nil { pendingInput")
target = section("    fileprivate func readingReturnTarget(for turnID:", "    private func readingKeyboardOffset")
adjustment = section("            let mayMove = absoluteTarget != nil",
                     "            if absoluteTarget == nil, !context.structural, context.viewportHeight == nil,")
fixture = """import Foundation
import CoreGraphics
enum NativeChatScrollTarget {
    case rowBottom(UUID, CGFloat)
    case readingTurn(UUID)
    case bottom
}
enum UIAccessibility { static var isReduceMotionEnabled = false }
struct Turn { var firstMessageID = UUID(); var conversationID = UUID() }
struct Insets { var top: CGFloat = 0; var bottom: CGFloat = 329 }
struct Configuration { var viewportInsets = Insets(); var readingTurnID: UUID? }
struct Input {
    var configuration = Configuration()
    var hasLater = false
    var sessionID: AnyHashable = UUID()
    var publicationID = UUID()
    var turn: Turn?
    var readingSendPlacementID: UUID?
    func committedReadingTurn() -> Turn? { turn }
}
struct Row { var id = UUID(); var isMessage = true }
struct Geometry {
    var readingRoom: CGFloat = 400
    var paddedEnd: CGFloat = 1000
    var measurable = true
    func frame(for row: UUID) -> CGRect? {
        measurable ? CGRect(x:0, y:1050, width:320, height:200) : nil
    }
    func offset(for target: NativeChatScrollTarget) -> CGFloat? { paddedEnd }
}
struct List {
    var adjustedContentInset = Insets()
    var contentOffset = CGPoint(x: 0, y: 893)
}
struct Fixture {
    var input = Input()
    var layout = Geometry()
    var collection = List()
    var rows = [Row(), Row(isMessage: false)]
    var rowByID = [UUID:Row]()
    var newSet = Set<UUID>()
    var applied = false
    mutating func apply(_ next:Input) {
""" + admission + """
        applied = true
    }
""" + target + """
}
let turn = Turn()
let id = turn.firstMessageID
var checked = 0
func verify(_ condition:Bool, _ name:String) {
    precondition(condition, name)
    checked += 1
}
for shrink: CGFloat in [-20, 0, 0.5, 6, 295] {
    for variant in 0..<7 {
        var f = Fixture()
        f.input.sessionID = AnyHashable(turn.conversationID)
        var next = f.input
        next.configuration.viewportInsets.bottom -= shrink
        next.turn = turn
        switch variant {
        case 1: next.turn = nil
        case 2: next.publicationID = UUID()
        case 3: next.readingSendPlacementID = id
        case 4: f.rowByID[id] = Row(id:id)
        case 5: f.newSet = [id]
        case 6: next.turn?.conversationID = UUID()
        default: break
        }
        f.apply(next)
        verify(f.applied == (variant != 0 || shrink <= 0), "keyboard, identity, revision or item")
    }
}
var f = Fixture()
f.input.configuration.readingTurnID = id
guard case let .rowBottom(last, y)? = f.readingReturnTarget(for:id) else { fatalError("no target") }
verify(last == f.rows[0].id && y == 650, "use last message, excluding reading room")
verify(f.readingReturnTarget(for:UUID()) == nil, "wrong turn")
UIAccessibility.isReduceMotionEnabled = true
verify(f.readingReturnTarget(for:id) == nil, "reduced motion")
UIAccessibility.isReduceMotionEnabled = false
for variant in 0..<6 {
    var c = f
    switch variant {
    case 0: c.input.hasLater = true
    case 1: c.rows.removeAll()
    case 2: c.layout.readingRoom = 0
    case 3: c.collection.contentOffset.y = 192
    case 4: c.layout.measurable = false
    default: c.collection.contentOffset.y = 600
    }
    verify(c.readingReturnTarget(for:id) == nil, "ordinary navigation")
}
// A short offscreen question in the 5491 simulator trace moved the target
// from 1684.25 to 1558 pt when its estimated height was replaced.
struct Key { let id: UUID }
struct Measurement { let key: Key }
struct Invalidation {
    var measurement: Measurement?
    var structural = false
    var viewportHeight: CGFloat?
}
func correction(_ context: Invalidation, moving: UUID?, goal: UUID,
                measured: CGFloat = 1558, absoluteTarget: NativeChatScrollTarget? = nil) -> CGFloat {
    let target: NativeChatScrollTarget? = .readingTurn(goal)
    let oldTargetOffset: CGFloat? = 1684.25
    let measuredContentChanged = context.measurement != nil
    let sliceEstimatesChanged = false
    let collectionView: List? = List()
    let anchor: UUID? = nil
    let oldY: CGFloat? = nil
    func frame(for id: UUID) -> CGRect? { nil }
    func offset(for target: NativeChatScrollTarget) -> CGFloat? { measured }
    func externalViewportMotion() -> Bool { false }
    func isAnimatingReadingTurn(_ id: UUID) -> Bool { moving == id }
    var delta: CGFloat = 0
""" + adjustment + """
    return delta
}
let measuredQuestion = Invalidation(measurement: Measurement(key: Key(id: id)))
let otherRow = Invalidation(measurement: Measurement(key: Key(id: UUID())))
for position: CGFloat in [1558, 1684.25, 1830] {
    let change = position - 1684.25
    verify(correction(measuredQuestion, moving: id, goal: id, measured: position) == 0,
           "only the running animation may move to the new question height")
    for other in [nil, UUID()] as [UUID?] {
        verify(correction(measuredQuestion, moving: other, goal: id, measured: position) == change,
               "settled, cancelled or different turn still anchors")
    }
    verify(correction(otherRow, moving: id, goal: id, measured: position) == change,
           "reflow above the active question still anchors")
}
var insertion = measuredQuestion
insertion.structural = true
verify(correction(insertion, moving: id, goal: id) == -126.25, "structural updates retain their adjustment")
verify(correction(measuredQuestion, moving: id, goal: id, absoluteTarget: .bottom) == 1558 - 893,
       "an explicit landing still takes precedence")
print("PASS", checked, "reading turn checks")
"""

if __name__ == "__main__":
    with TemporaryDirectory(prefix="reading-turn-") as tmp:
        path = Path(tmp) / "check.swift"
        path.write_text(fixture)
        run(["xcrun", "swift", str(path)], check=True)

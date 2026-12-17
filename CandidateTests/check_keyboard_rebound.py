"""Evaluate the production keyboard inset condition with simulated scroll states."""
import subprocess
import sys
from pathlib import Path

root = Path(sys.argv[1]) if len(sys.argv) > 1 else Path(__file__).resolve().parents[1]
source = (root / "Mocca/NativeChatTranscript.swift").read_text()
i = source.index("    private func shouldDeferKeyboardInset()")
guard = source[i:source.index("    private func refreshVisibleCells()", i)]
i = source.index("            if self.defersKeyboardInset,")
release = source[i:source.index("            if self.pendingReadingPlacementID", i)]
i = source.index("        defersKeyboardInset = !structural")
decide = source[i:source.index("\n", i)]
test = """import Foundation

struct Insets { var top: CGFloat = 48; var bottom: CGFloat = 34 }
struct Gesture { var numberOfTouches = 0 }
final class Collection {
    var isDecelerating = true, isTracking = false, isDragging = true
    var selectionAutoscrolling = false
    var contentInset = Insets(), safeAreaInsets = Insets(), panGestureRecognizer = Gesture()
    var contentOffset = CGPoint(x: 0, y: 1120)
    let window = NSObject()
    var events: [String] = []
    func setNeedsLayout() { events.append("request") }
    func layoutIfNeeded() { events.append("layout") }
}
struct Row { var id = UUID(); var revision = 1; var isMessage = true }
struct Key { let id: UUID; let revision: Int }
enum Target { case bottom }
struct Layout {
    var measured = true, edge: CGFloat? = 1000
    var readingRoom: CGFloat = 0, streamingBottomSlack: CGFloat = 0
    func isMeasured(_ key: Key) -> Bool { measured }
    func offset(for target: Target) -> CGFloat? { edge }
}
struct Config { var viewportInsets = Insets(bottom: 329) }
struct Driver { var externalViewportMotion = false }
struct Input {
    var readsRepliesFromStart = true, allowsReadingEditFollow = true, hasLater = false
    var streamingTailID: UUID?, disclosureOperation: UUID?
    var configuration = Config(), driver = Driver()
    var sessionID: AnyHashable = UUID()
}
final class TextInput {
    struct Identity { let conversationID = UUID() }
    let identity = Identity()
    var window: NSObject?
}
enum ComposerTextSelectionInteractionGate { static var focusedComposerInput: TextInput? }
final class Fixture {
    var userGesture = true, touching = false, defersKeyboardInset = false
    var collection = Collection(), layout = Layout(), rows = [Row()], input = Input()
    var command: UUID?, pendingReadingPlacementID: UUID?
    var structural = false, changed = [UUID](), contextChanged = false
    let editor = TextInput()
    init() {
        editor.window = collection.window
        ComposerTextSelectionInteractionGate.focusedComposerInput = editor
        input.sessionID = AnyHashable(editor.identity.conversationID)
    }
""" + guard + """
    func apply() {
""" + decide + """
    }
    func publish() {
""" + release + """
    }
}
var checks = 0
func check(_ name: String, _ expected: Bool = false, _ setup: (Fixture) -> Void) {
    let f = Fixture()
    setup(f)
    f.apply()
    precondition(f.defersKeyboardInset == expected, name)
    checks += 1
}
check("released but UIKit still reports dragging", true) { _ in }
check("plain deceleration", true) { $0.collection.isDragging = false }
check("gap from history") { $0.collection.contentOffset.y = 800 }
check("exact edge") { $0.collection.contentOffset.y = 1000 }
check("rounding") { $0.collection.contentOffset.y = 1000.5 }
check("light rebound") { $0.collection.contentOffset.y = 1017 }
check("last small rebound") { $0.collection.contentOffset.y = 1032 }
check("deep rebound", true) { $0.collection.contentOffset.y = 1032.5 }
check("resting") { $0.collection.isDecelerating = false }
check("programmatic") { $0.userGesture = false }
check("new touch") { $0.touching = true }
check("contact on pan") { $0.collection.panGestureRecognizer.numberOfTouches = 1 }
check("tracking") { $0.collection.isTracking = true }
check("selection") { $0.collection.selectionAutoscrolling = true }
check("classic") { $0.input.readsRepliesFromStart = false }
check("automatic following off") { $0.input.allowsReadingEditFollow = false }
check("earlier window") { $0.input.hasLater = true }
check("still streaming") { $0.input.streamingTailID = UUID() }
check("disclosure") { $0.input.disclosureOperation = UUID() }
check("position command") { $0.command = UUID() }
check("send") { $0.pendingReadingPlacementID = UUID() }
check("active keyboard animator") { $0.input.driver.externalViewportMotion = true }
check("small height change") { $0.input.configuration.viewportInsets.bottom = 110 }
check("top changed") { $0.input.configuration.viewportInsets.top = 0 }
check("keyboard switch") { $0.collection.contentInset.bottom = 220 }
check("short reply") { $0.layout.readingRoom = 70 }
check("stream slack") { $0.layout.streamingBottomSlack = 22 }
check("no edge") { $0.layout.edge = nil }
check("no messages") { $0.rows = [] }
check("unmeasured tail") { $0.layout.measured = false }
check("no composer") { _ in ComposerTextSelectionInteractionGate.focusedComposerInput = nil }
check("other window") { $0.editor.window = NSObject() }
check("other conversation") { $0.input.sessionID = AnyHashable(UUID()) }
check("structural change") { $0.structural = true }
check("edited row") { $0.changed.append(UUID()) }
check("different publication") { $0.contextChanged = true }
for interrupted in [true, false] {
    let f = Fixture()
    f.apply()
    f.publish()
    precondition(f.defersKeyboardInset && f.collection.events.isEmpty && f.collection.contentInset.bottom == 34)
    f.input.configuration.viewportInsets.bottom = 325
    if interrupted { f.collection.isTracking = true } else { f.collection.isDecelerating = false }
    f.publish()
    f.publish()
    precondition(!f.defersKeyboardInset && f.collection.contentInset.bottom == 325)
    precondition(f.collection.events == ["request", "layout"])
    checks += 3
}
let hide = Fixture()
hide.apply()
hide.input.configuration.viewportInsets.bottom = 34
hide.apply()
hide.collection.isDecelerating = false
hide.publish()
precondition(hide.collection.events.isEmpty && hide.collection.contentInset.bottom == 34)
print("passed", checks + 1, "keyboard rebound checks")
"""
subprocess.run(["xcrun", "swift", "-"], input=test, text=True, check=True)

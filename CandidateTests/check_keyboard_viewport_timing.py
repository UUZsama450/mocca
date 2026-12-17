#!/usr/bin/env python3
"""Replay keyboard timing events against the production viewport policy on macOS."""
from pathlib import Path
import subprocess


def production_policy():
    source = (Path(__file__).resolve().parents[1] / "Mocca/RootView.swift").read_text()
    fields = source[source.index("    private(set) var animationDuration:"):
                    source.index("    private struct TranslationMotion")]
    methods = source[source.index("    func clearDeferredOpening(in scrollView:"):
                     source.index("    @discardableResult\n    func updateInputAnimations")]
    return "final class ViewportTiming {\n" + fields + methods + "}\n"


# These methods use the UIKit view only as an identity. Real notifications, CGRects
# and NSNumber payloads are provided by Foundation and CoreGraphics.
types = """
import Foundation
import CoreGraphics

final class UIScrollView {}
enum UIResponder {
    static let keyboardAnimationDurationUserInfoKey = "duration"
    static let keyboardAnimationCurveUserInfoKey = "curve"
    static let keyboardFrameBeginUserInfoKey = "from"
    static let keyboardFrameEndUserInfoKey = "to"
    static let keyboardWillHideNotification = Notification.Name("hide")
}
"""

cases = """
let willChange = Notification.Name("willChangeFrame")
let willShow = Notification.Name("willShow")
let closed = CGRect(x: 0, y: 874, width: 402, height: 0)
let open = CGRect(x: 0, y: 545, width: 402, height: 329)
let taller = CGRect(x: 0, y: 525, width: 402, height: 349)
let wider = CGRect(x: 0, y: 545, width: 430, height: 329)
let conversation = UUID(), otherChat = UUID()
let list = UIScrollView(), otherList = UIScrollView()

func event(_ name: Notification.Name, _ from: CGRect, _ to: CGRect,
           _ duration: Double, _ curve: Int) -> Notification {
    Notification(name: name, userInfo: [
        "from": from, "to": to, "duration": NSNumber(value: duration), "curve": NSNumber(value: curve)
    ])
}

var checks = 0
func check(_ value: Bool, _ reason: String) {
    precondition(value, reason)
    checks += 1
}

let opening = event(willChange, closed, open, 0.3833, 7)
let repeated = event(willShow, open, open, 0, 0)

func started(queued: Bool = true) -> ViewportTiming {
    let clock = ViewportTiming()
    clock.updateViewportTiming(from: opening, mayDeferOpening: queued, conversationID: conversation, scrollView: list)
    return clock
}

for name in [willChange, willShow] {
    let clock = started()
    for _ in 0..<3 {
        clock.updateViewportTiming(from: event(name, open, open, 0, 1), mayDeferOpening: false,
                                   conversationID: conversation, scrollView: list)
        check(clock.animationDuration == 0.3833 && clock.animationCurve == 7, "repeated endpoint lost its opening")
    }
}

let rounded = open.offsetBy(dx: 0, dy: -1.0 / 3)
for name in [willChange, willShow] {
    for (from, to) in [(rounded, rounded), (closed, open), (closed, rounded)] {
        let clock = started()
        let duration = clock.updateViewportTiming(from: event(name, from, to, 0, 2), mayDeferOpening: false,
                                                  conversationID: conversation, scrollView: list)
        check(duration == nil, "a duplicate would interrupt the input animation")
        check(clock.animationDuration == 0.3833 && clock.animationCurve == 7, "a duplicate reset the list clock")
    }
}

// A fixed bottom edge can leave one measured top edge one pixel away.
let onePixelUp = CGRect(x: 0, y: open.minY - 1.0 / 3, width: 402, height: open.height + 1.0 / 3)
let onePixelDown = CGRect(x: 0, y: open.minY + 1.0 / 3, width: 402, height: open.height - 1.0 / 3)
for shifted in [onePixelUp, onePixelDown] {
    for (from, to) in [(open, shifted), (shifted, open)] {
        let clock = started()
        for name in [willChange, willShow] {
            let duration = clock.updateViewportTiming(from: event(name, from, to, 0, 0), mayDeferOpening: false,
                                                      conversationID: conversation, scrollView: list)
            check(duration == nil, "a stationary repeat rounded just one frame")
            check(clock.animationDuration == 0.3833 && clock.animationCurve == 7, "lost deferred animation")
        }
    }
}

let paired = started()
paired.updateViewportTiming(from: event(willShow, closed, open, 0.34, 5), mayDeferOpening: false,
                            conversationID: conversation, scrollView: list)
paired.updateViewportTiming(from: repeated, mayDeferOpening: false, conversationID: conversation, scrollView: list)
check(paired.animationDuration == 0.34 && paired.animationCurve == 5, "drag ended between opening callbacks")

for (name, from, to, chat, view) in [
    (willChange, onePixelUp, onePixelDown, conversation, list),
    (willChange, open.offsetBy(dx: 1, dy: 0), open, conversation, list),
    (willChange, wider, open, conversation, list),
    (willChange, open.offsetBy(dx: 0, dy: 0.6), open.offsetBy(dx: 0, dy: 0.3), conversation, list),
    (willShow, open.insetBy(dx: 0, dy: -1), open, conversation, list),
    (willShow, onePixelUp, open, otherChat, list),
    (willShow, open, onePixelDown, conversation, otherList),
    (UIResponder.keyboardWillHideNotification, open, onePixelDown, conversation, list),
    (willChange, taller, open, conversation, list),
    (willChange, closed, open.offsetBy(dx: 0, dy: 1), conversation, list),
    (willChange, closed, open.offsetBy(dx: 1, dy: 0), conversation, list),
    (willChange, closed, open.insetBy(dx: 0, dy: -1), conversation, list),
    (willChange, open, taller, conversation, list), (willChange, taller, taller, conversation, list),
    (willChange, wider, wider, conversation, list), (UIResponder.keyboardWillHideNotification, open, closed, conversation, list),
    (UIResponder.keyboardWillHideNotification, open, open, conversation, list),
    (willShow, open, open, otherChat, list), (willShow, open, open, conversation, otherList)
] {
    let clock = started()
    let duration = clock.updateViewportTiming(from: event(name, from, to, 0, 2), mayDeferOpening: false,
                                              conversationID: chat, scrollView: view)
    check(duration == 0, "the input must receive an independent immediate update")
    check(clock.animationDuration == 0 && clock.animationCurve == 2, "an independent immediate change must take effect")
    clock.updateViewportTiming(from: opening, mayDeferOpening: true, conversationID: chat, scrollView: view)
    check(clock.animationDuration == 0.3833 && clock.animationCurve == 7, "a later opening must have its own timing")
}

let interrupted = started()
interrupted.clearDeferredOpening(in: otherList)
interrupted.updateViewportTiming(from: repeated, mayDeferOpening: false, conversationID: conversation, scrollView: list)
check(interrupted.animationDuration == 0.3833, "unrelated list cleared an opening")
interrupted.clearDeferredOpening(in: list)
interrupted.updateViewportTiming(from: repeated, mayDeferOpening: false, conversationID: conversation, scrollView: list)
check(interrupted.animationDuration == 0, "released opening kept old timing")

let ordinary = started(queued: false)
ordinary.updateViewportTiming(from: repeated, mayDeferOpening: false, conversationID: conversation, scrollView: list)
check(ordinary.animationDuration == 0 && ordinary.animationCurve == 0, "ordinary restoration changed")

let instant = ViewportTiming()
instant.updateViewportTiming(from: event(willChange, closed, open, 0, 2), mayDeferOpening: true,
                             conversationID: conversation, scrollView: list)
check(instant.animationDuration == 0 && instant.animationCurve == 2, "genuinely immediate opening animated")

let invalid = started()
invalid.updateViewportTiming(from: event(willChange, open, taller, .nan, 3), mayDeferOpening: false,
                             conversationID: conversation, scrollView: list)
check(invalid.animationDuration == 0.3833 && invalid.animationCurve == 3, "invalid timing replaced valid duration")
print("passed", checks)
"""

if __name__ == "__main__":
    subprocess.run(["xcrun", "swift", "-"], input=types + production_policy() + cases, text=True, check=True)

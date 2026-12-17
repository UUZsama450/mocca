// swiftc Mocca/OffscreenStreamingDisplayPolicy.swift CandidateTests/check_streaming_display.swift -o /tmp/check-streaming-display
import Foundation

@main
enum StreamingDisplayChecks {
    static func main() {
        var checks = 0
        func expect(_ name: String, _ expected: OffscreenStreamingDisplayDesiredState,
                    height: CGFloat = 600, detached: Bool = true, moving: Bool = true,
                    bottom: Bool = false, near: Bool = false, tail: CGFloat? = 700,
                    lazy: Bool = false, suspended: Bool = true) {
            let input = OffscreenStreamingDisplayPolicyInput(
                viewportHeight: height, userDetachedFromTail: detached, isScrolling: moving,
                isAtBottom: bottom, isNearBottom: near, liveTailMaxY: tail,
                lazyTailIsBelowViewport: lazy, isCurrentlySuspended: suspended
            )
            precondition(OffscreenStreamingDisplayPolicy.desiredState(for: input) == expected, name)
            checks += 1
        }

        expect("leave tail", .active, suspended: false)
        expect("drag back to last line and hold", .inactive, near: true, tail: 575)
        expect("reach exact bottom with stale frame", .inactive, bottom: true)
        expect("near bottom before layout", .inactive, near: true, tail: nil, lazy: true)
        expect("hold at bottom", .inactive, bottom: true, near: true, suspended: false)
        expect("hold after one extra line", .inactive, near: true, tail: 629, suspended: false)
        expect("scroll back into history", .active, tail: 664, suspended: false)
        expect("visible behind composer", .inactive, tail: 536)
        expect("visible in exposed strip below composer", .inactive, tail: 587)
        expect("at viewport edge", .inactive, tail: 600)
        expect("last line partly visible", .inactive, tail: 607)
        expect("reveal threshold", .inactive, tail: 632)
        expect("outside reveal threshold", .active, tail: 632.5)
        expect("pause hysteresis", .inactive, tail: 632.5, suspended: false)
        expect("under the fold", .active, tail: 662)
        expect("no concrete frame yet", .active, tail: nil, lazy: true)
        expect("invalid live tail", .active, tail: .nan)
        expect("do not enter full idle catch-up zone while moving", .active, tail: 960)
        expect("last line extends ten points past screen", .inactive, tail: 610)
        expect("still reading above bottom", .active, tail: 650)
        expect("release near tail", .inactive, moving: false, tail: 960)
        expect("release far above tail", .active, moving: false, tail: 961)
        expect("lazy tail offscreen", .active, tail: nil, lazy: true, suspended: false)
        expect("unmeasured tail", .inactive, tail: nil, suspended: false)
        expect("clearance", .inactive, tail: 663, suspended: false)
        expect("automatic following", .inactive, detached: false, suspended: false)
        expect("invalid viewport", .inactive, height: .nan)
        expect("zero viewport", .inactive, height: 0)

        // A visible tail only releases the offscreen reason, never a drawer's.
        var ledger = StreamingTextDisplaySuspensionLedger()
        precondition(ledger.set(.detachedTail, suspended: true) == .began)
        precondition(ledger.set(.drawer, suspended: true) == .unchanged)
        precondition(ledger.set(.detachedTail, suspended: false) == .unchanged)
        precondition(ledger.isSuspended)
        precondition(ledger.set(.drawer, suspended: false) == .ended)
        print("Streaming display: passed \(checks + 5)")
    }
}

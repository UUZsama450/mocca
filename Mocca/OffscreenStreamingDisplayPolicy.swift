import Foundation

enum StreamingTextDisplaySuspensionOwner: Hashable {
    case nonStreamingReply
    case drawer
    case unselectedConversation
    case detachedTail
    case codeDisclosure(UUID)
}

enum StreamingTextDisplaySuspensionTransition: Equatable {
    case unchanged
    case began
    case ended
}

struct StreamingTextDisplaySuspensionLedger {
    private(set) var owners = Set<StreamingTextDisplaySuspensionOwner>()

    var isSuspended: Bool {
        !owners.isEmpty
    }

    func contains(_ owner: StreamingTextDisplaySuspensionOwner) -> Bool {
        owners.contains(owner)
    }

    mutating func set(
        _ owner: StreamingTextDisplaySuspensionOwner,
        suspended: Bool
    ) -> StreamingTextDisplaySuspensionTransition {
        let wasSuspended = isSuspended
        if suspended {
            owners.insert(owner)
        } else {
            owners.remove(owner)
        }

        switch (wasSuspended, isSuspended) {
        case (false, true):
            return .began
        case (true, false):
            return .ended
        default:
            return .unchanged
        }
    }
}

enum OffscreenStreamingDisplayDesiredState: Equatable {
    case inactive
    case active
}

struct OffscreenStreamingDisplayPolicyInput {
    let viewportHeight: CGFloat
    let userDetachedFromTail: Bool
    let isScrolling: Bool
    let isAtBottom: Bool
    let isNearBottom: Bool
    let liveTailMaxY: CGFloat?
    let lazyTailIsBelowViewport: Bool
    let isCurrentlySuspended: Bool
}

enum OffscreenStreamingDisplayPolicy {
    static let acquireClearance: CGFloat = 64
    static let catchUpViewportMultiplier: CGFloat = 1.6

    static func desiredState(
        for input: OffscreenStreamingDisplayPolicyInput
    ) -> OffscreenStreamingDisplayDesiredState {
        guard input.viewportHeight.isFinite,
              input.viewportHeight > 0 else {
            return .inactive
        }

        // Resume text as soon as the reader reaches the tail. The scroll
        // gesture still owns the viewport and keeps auto-follow paused.
        if input.isAtBottom || input.isNearBottom {
            return .inactive
        }

        let concreteTailIsSafelyBelow = input.liveTailMaxY.map {
            $0.isFinite
                && $0 >= input.viewportHeight + acquireClearance
        } ?? false
        let tailIsSafelyBelow = concreteTailIsSafelyBelow
            || input.lazyTailIsBelowViewport

        if input.isCurrentlySuspended {
            // The last line can straddle the screen edge below the composer.
            // Use half the pause margin so small movements cannot toggle both.
            let limit = input.isScrolling
                ? input.viewportHeight + acquireClearance / 2
                : input.viewportHeight * catchUpViewportMultiplier
            if let end = input.liveTailMaxY, end.isFinite, end <= limit {
                return .inactive
            }
            if input.isScrolling {
                return .active
            }
        }

        return input.userDetachedFromTail && tailIsSafelyBelow ? .active : .inactive
    }
}

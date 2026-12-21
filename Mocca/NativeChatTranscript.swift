import SwiftUI
import UIKit
import Combine
import Observation

/// A discrete hosted disclosure can animate its cell size for the lifetime of
/// the existing SwiftUI animation. Ordinary streaming and paging stay atomic.
@MainActor
struct NativeChatRowDisclosureMotion {
    let begin: () -> UUID?
    let end: (UUID) -> Void

    func animate(_ animation: Animation, completion: (() -> Void)? = nil, changes: () -> Void) {
        guard let operation = begin() else {
            if let completion {
                withAnimation(animation, completionCriteria: .removed, changes, completion: completion)
            } else {
                withAnimation(animation, changes)
            }
            return
        }
        var transaction = Transaction(animation: animation)
        transaction.nativeChatDisclosureOperation = operation
        transaction.addAnimationCompletion(criteria: .removed) {
            end(operation)
            completion?()
        }
        withTransaction(transaction, changes)
    }

    /// A measured disclosure animates its own height. Only its button may
    /// acquire reading ownership; automatic stream transitions must retain
    /// the existing follow owner. Keep collection sizing atomic in both cases.
    func beginManualMeasuredDisclosure() {
        if let operation = begin() { end(operation) }
    }

}

private struct NativeChatRowDisclosureMotionKey: EnvironmentKey {
    static let defaultValue: NativeChatRowDisclosureMotion? = nil
}

private struct NativeChatDisclosureOperationKey: TransactionKey {
    static let defaultValue: UUID? = nil
}

private extension Transaction {
    var nativeChatDisclosureOperation: UUID? {
        get { self[NativeChatDisclosureOperationKey.self] }
        set { self[NativeChatDisclosureOperationKey.self] = newValue }
    }
}

extension EnvironmentValues {
    var nativeChatRowDisclosureMotion: NativeChatRowDisclosureMotion? {
        get { self[NativeChatRowDisclosureMotionKey.self] }
        set { self[NativeChatRowDisclosureMotionKey.self] = newValue }
    }
}

/// The row's measured bottom can be followed within the self-sizing pass.
struct NativeChatStableStreamingBottomKey: PreferenceKey {
    enum Source: Equatable { case code, reasoningCollapse }
    static var defaultValue: Source? { nil }
    static func reduce(value: inout Source?, nextValue: () -> Source?) {
        if let next = nextValue(), value != .reasoningCollapse { value = next }
    }
}

/// A publication describes every row, but UIKit only needs content for the
/// rows it hosts. Keep that construction out of unrelated ChatView updates.
@MainActor
private final class NativeChatRowContent {
    private var builder: (@MainActor () -> AnyView)?
    private var cached: AnyView?

    init(_ builder: @escaping @MainActor () -> AnyView) {
        self.builder = builder
    }

    var view: AnyView {
        if let cached { return cached }
        let content = builder!()
        cached = content
        builder = nil
        #if DEBUG
        ComposerLayoutWorkProbe.hit("row.content.materialized")
        #endif
        return content
    }
}

#if DEBUG
private enum NativeChatRowContentProbe {
    static let eager = ProcessInfo.processInfo.arguments.contains("-eagerNativeChatRows")
}
#endif

struct NativeChatRow {
    let id: UUID
    let markdownSlice: MarkdownViewportSlice?
    let revision: AnyHashable
    private let contentBox: NativeChatRowContent
    @MainActor var content: AnyView { contentBox.view }
    var isMessage = true
    let historyPadding: CGFloat
    var sendOrigin: ComposerSendOrigin? = nil
    let automaticDetail: (id: UUID, thinking: Bool)?
    let catchingUpReasoning: Bool

    @MainActor
    init(id: UUID, markdownSlice: MarkdownViewportSlice? = nil, revision: AnyHashable,
         content: @autoclosure @escaping @MainActor () -> AnyView,
         isMessage: Bool = true, historyPadding: CGFloat = 0, sendOrigin: ComposerSendOrigin? = nil,
         automaticDetail: (id: UUID, thinking: Bool)? = nil, catchingUpReasoning: Bool = false) {
        self.automaticDetail = automaticDetail
        self.catchingUpReasoning = catchingUpReasoning
        self.id = id
        self.revision = revision
        self.markdownSlice = markdownSlice
        contentBox = NativeChatRowContent(content)
        self.isMessage = isMessage
        self.historyPadding = historyPadding
        self.sendOrigin = sendOrigin
        #if DEBUG
        ComposerLayoutWorkProbe.hit("row.content.created")
        if NativeChatRowContentProbe.eager { _ = contentBox.view }
        #endif
    }
}

// A hosting configuration can re-create an outgoing text view while UIKit
// reuses the cell. This is an identity check, not a visibility check. An
// offscreen cell still owns its contents until its host is actually retired.
struct NativeChatTextHost: EnvironmentKey {
    static let defaultValue: NativeChatTextHost? = nil
    weak var cell: UICollectionViewCell?
    let id: UUID

    @MainActor var isRetired: Bool {
        (cell as? NativeChatCell)?.measurementHostID != id
    }
}

private struct NativeChatReadingSendOffsetKey: EnvironmentKey {
    static let defaultValue: CGFloat? = nil
}

private struct NativeChatSendOffsetKey: EnvironmentKey {
    static let defaultValue: CGFloat? = nil
}

extension EnvironmentValues {
    var nativeChatTextHost: NativeChatTextHost? {
        get { self[NativeChatTextHost.self] }
        set { self[NativeChatTextHost.self] = newValue }
    }

    var nativeChatReadingSendOffset: CGFloat? {
        get { self[NativeChatReadingSendOffsetKey.self] }
        set { self[NativeChatReadingSendOffsetKey.self] = newValue }
    }

    var nativeChatSendOffset: CGFloat? {
        get { self[NativeChatSendOffsetKey.self] }
        set { self[NativeChatSendOffsetKey.self] = newValue }
    }
}

struct NativeChatLayoutConfiguration: Equatable {
    static let readingTopMargin: CGFloat = 28
    static let minimumReplyFraction: CGFloat = 0.75
    var readingComposerHeight: CGFloat = 0
    var top: CGFloat = 22
    var bottom: CGFloat = 22
    var gap: CGFloat = 30
    var readingTurnID: UUID?
    var readingTopPadding: CGFloat = 0
    var viewportInsets: UIEdgeInsets = .zero
    var minimumIncludesTopInset = true
    var alignShortContentToBottom = false
    // Space between a bottom-pinned message and the composer's upper edge.
    var bottomFollowClearance: CGFloat = 0
    // Native split navigation can finish resizing its child after UIKit's
    // animated bounds invalidation. Opt in only for that presentation.
    var reconcilesContainerWidth = false
}

struct NativeChatDebugWindow {
    let start: Int
    let end: Int
    let total: Int
}

struct NativeChatRowFramePreferenceKey: PreferenceKey {
    static var defaultValue: [UUID: CGRect] { [:] }
    static func reduce(value: inout [UUID: CGRect], nextValue: () -> [UUID: CGRect]) {
        value.merge(nextValue(), uniquingKeysWith: { _, new in new })
    }
}

enum NativeChatScrollTarget {
    case top
    case bottom
    case row(UUID, UnitPoint)
    case rowBottom(UUID, CGFloat)
    case rowTop(UUID, CGFloat)
    case readingTurn(UUID)
}

enum NativeChatScrollTiming: String {
    case easeOut, easeInOut, smooth, system, send, edge

    @MainActor
    fileprivate func animator(duration: TimeInterval) -> UIViewPropertyAnimator? {
        switch self {
        case .system, .send, .edge:
            return nil
        case .easeOut:
            return UIViewPropertyAnimator(duration: duration, curve: .easeOut)
        case .easeInOut:
            return UIViewPropertyAnimator(duration: duration, curve: .easeInOut)
        case .smooth:
            let spring = Spring.smooth(duration: duration, extraBounce: 0)
            let timing = UISpringTimingParameters(
                mass: CGFloat(spring.mass), stiffness: CGFloat(spring.stiffness),
                damping: CGFloat(spring.damping), initialVelocity: .zero)
            return UIViewPropertyAnimator(duration: duration, timingParameters: timing)
        }
    }
}

/// A send trajectory also used by long edge-button navigation. A measured
/// destination can move while cells appear;
/// join the remaining segment at the last presented position AND velocity.
private struct NativeChatSendTrajectory {
    private static let readingEntrance = UnitCurve.bezier(
        startControlPoint: UnitPoint(x: 0.18, y: 0),
        endControlPoint: UnitPoint(x: 0.24, y: 1))
    private var entrance: UnitCurve?
    private var origin: CGFloat
    private var destination: CGFloat
    private var initialVelocity: CGFloat = 0
    private var start: TimeInterval
    private var duration: TimeInterval
    private let nominalDuration: TimeInterval
    private var lastTime: TimeInterval
    private var lastPosition: CGFloat
    private var lastVelocity: CGFloat = 0

    init(origin: CGFloat, destination: CGFloat, start: TimeInterval, duration: TimeInterval,
         target: NativeChatScrollTarget) {
        if case .readingTurn = target { entrance = Self.readingEntrance }
        self.origin = origin
        self.destination = destination
        self.start = start
        self.duration = duration
        self.nominalDuration = duration
        self.lastTime = start
        self.lastPosition = origin
    }

    mutating func advance(to target: CGFloat, from current: CGFloat, at time: TimeInterval)
        -> (position: CGFloat, velocity: CGFloat, finished: Bool) {
        if target != destination || abs(current - lastPosition) > 0.5 {
            // Once in flight, rejoin the measured destination at the displayed velocity.
            if lastTime > start { entrance = nil }
            let distance = target - current
            // Preserve velocity when it still points toward the measured end.
            // If layout has moved the end behind us, braking to zero avoids
            // carrying momentum farther away from the now-correct endpoint.
            initialVelocity = lastVelocity * distance > 0 ? lastVelocity : 0
            let remaining = max(0, start + duration - lastTime)
            // A last-frame measurement still gets a short settling segment
            // (80 ms for the ordinary send), using this same display link.
            duration = max(remaining, nominalDuration / 4)
            if initialVelocity != 0 {
                // A cubic with zero ending velocity is monotone for v*T <= 3*d.
                // Shorten its duration rather than clamping the joining speed.
                duration = min(duration, Double(3 * abs(distance / initialVelocity)))
            }
            origin = current
            destination = target
            start = lastTime
        }
        let elapsed = max(0, time - start)
        let t = CGFloat(duration > 0 ? min(1, elapsed / duration) : 1)
        let distance = destination - origin
        let position: CGFloat
        let velocity: CGFloat
        if let entrance {
            position = origin + distance * entrance.value(at: t)
            velocity = t > 0 && t < 1 ? distance * entrance.velocity(at: t) / duration : 0
        } else {
            position = origin + distance * t * t * (3 - 2 * t)
                + initialVelocity * CGFloat(duration) * t * (1 - t) * (1 - t)
            velocity = t < 1 && duration > 0
                ? distance * 6 * t * (1 - t) / CGFloat(duration)
                    + initialVelocity * (1 - t) * (1 - 3 * t)
                : 0
        }
        lastTime = time
        lastPosition = position
        lastVelocity = velocity
        return (position, velocity, t == 1)
    }
}

enum NativeChatRowResizeAnchor { case top, bottom, transcriptBottom }

struct NativeChatReadingEnd {
    let turnID: UUID
    let tailID: UUID
    var requiresKeyboard: Bool
    var keyboardOpened = false
    var arrivalOffset: CGFloat? = nil
}

enum NativeChatScrollPhase: Equatable {
    case idle, tracking, interacting, decelerating, animating
}

struct NativeChatScrollGeometry: Equatable {
    let publicationID: AnyHashable
    let sessionID: AnyHashable
    /// The inner message frames, in viewport coordinates; not padded cell frames.
    let frames: [UUID: CGRect]
    let bottomSpacerFrame: CGRect
    let messageBottomClearance: CGFloat
    let readingTurnID: UUID?
    let contentSize: CGSize
    let minimumContentHeight: CGFloat
    let contentInsets: UIEdgeInsets
    let contentOffset: CGPoint
    let containerSize: CGSize
    let visibleRect: CGRect
    // Use the last row and the composer from this same layout pass. The
    // scrollable extent can also contain reading room or streaming slack.
    var messageBottomDistance: CGFloat {
        bottomSpacerFrame.minY + messageBottomClearance + contentInsets.bottom - containerSize.height
    }
    var hasTemporaryBottomSpace: Bool { bottomSpacerFrame.height > messageBottomClearance + 0.5 }
    var rowFrames: [UUID: CGRect] { frames }
    var insets: UIEdgeInsets { contentInsets }
    var viewportSize: CGSize { containerSize }
}

struct NativeChatScrollPhaseChange {
    let oldPhase: NativeChatScrollPhase
    let newPhase: NativeChatScrollPhase
    let geometry: NativeChatScrollGeometry?
}

struct NativeChatViewportMetrics {
    let size: CGSize
    let contentSize: CGSize
    let insets: UIEdgeInsets
    let offset: CGPoint
    var composerBottomClearance: CGFloat = 0
    var viewportHeight: CGFloat { max(0, size.height - insets.top - insets.bottom) }
    var bottomOffsetY: CGFloat { max(-insets.top, contentSize.height - size.height + insets.bottom) }
    func hasSameLayout(as other: Self) -> Bool {
        size == other.size && contentSize == other.contentSize && insets == other.insets
    }
}

struct NativeChatViewportLayoutChange {
    let scrollView: UIScrollView
    let publicationID: AnyHashable
    let sessionID: AnyHashable
    let previous: NativeChatViewportMetrics
    let current: NativeChatViewportMetrics
    let presentedOffsetBeforeLayout: CGFloat?
    let readingKeyboardOffset: CGFloat?
    let composerTranscriptLift: Bool
}

/// Keep each contact independent: a fresh long press may stop deceleration.
/// Dragging is still rejected, and the recognizer's movement tolerance prevents
/// the same scrolling contact from turning into a reaction when it pauses.
@MainActor enum MessageBlankLongPressGuard {
    static func allowsRecognition(in view: UIView?) -> Bool {
        var ancestor = view
        while let current = ancestor {
            if let transcript = current as? NativeChatCollectionView {
                return !transcript.isDragging
            }
            ancestor = current.superview
        }
        return true
    }
}

fileprivate final class NativeChatCollectionView: UICollectionView, TextSelectionAutoscrollHost, UIGestureRecognizerDelegate {
    fileprivate weak var transcriptTouchObserver: NativeChatTouchObserver?

    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
    ) -> Bool {
        // A dismissal can leave a recognized single tap behind while a fresh
        // contact starts, including on the same long text view. Use the live
        // contact's phase to exclude completed contacts. A repeated screen
        // point can target a different view as the keyboard moves the text;
        // preserve multi-tap selection when the text target is still the same.
        guard gestureRecognizer === panGestureRecognizer,
              let tap = otherGestureRecognizer as? UITapGestureRecognizer,
              tap.numberOfTapsRequired == 1, tap.numberOfTouchesRequired == 1,
              tap.state == .ended,
              let text = tap.view as? UITextView, !text.isEditable,
              text.isDescendant(of: self),
              panGestureRecognizer.numberOfTouches == 1,
              let observer = transcriptTouchObserver,
              observer.hasLiveSingleContact,
              let beganView = observer.beganTouchView else { return false }
        if beganView === text || beganView.isDescendant(of: text) {
            // An existing selection keeps its handles and selection drags.
            return observer.beganTapCount == 1 && text.selectedRange.length == 0
        }
        return true
    }

    var selectionAutoscrollBottomClearance: CGFloat {
        (collectionViewLayout as? ReadingCollectionLayout)?.configuration.bottom ?? 0
    }
    var onSelectionAutoscrollBegan: (() -> Void)?
    var onSelectionAutoscrollEnded: (() -> Void)?
    private(set) var selectionAutoscrolling = false

    var onAnimatedTouchHitTest: (() -> Void)?

    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        let origin = bounds.origin
        if isUserInteractionEnabled, !isHidden, alpha >= 0.01, bounds.contains(point),
           event?.type == .touches {
            onAnimatedTouchHitTest?()
        }
        // UIKit supplied coordinates using the previous model bounds. Preserve
        // the physical window point if adopting presentation changed that origin.
        let adjusted = CGPoint(x: point.x + bounds.minX - origin.x,
                               y: point.y + bounds.minY - origin.y)
        let result = super.hitTest(adjusted, with: event)
        return result
    }

    func selectionAutoscrollDidBegin() {
        selectionAutoscrolling = true
        onSelectionAutoscrollBegan?()
    }
    func selectionAutoscrollDidEnd() {
        selectionAutoscrolling = false
        onSelectionAutoscrollEnded?()
    }
    var onViewportLayout: ((NativeChatViewportMetrics, NativeChatViewportMetrics, CGFloat?) -> Void)?
    var onContentLayoutCompleted: (() -> Void)?
    fileprivate private(set) var lastLayoutMetrics: NativeChatViewportMetrics?
    private var deliveringViewportLayout = false
    private var hasLaidOutViewport = false

    override func action(for layer: CALayer, forKey event: String) -> CAAction? {
        // A first send can mount this zero-sized view inside UIKit's keyboard
        // animation. Its clipping viewport must start at its real size, rather
        // than reveal the rows as bounds/position animate out from zero.
        if !hasLaidOutViewport, layer === self.layer,
           event == "bounds" || event == "position" {
            return NSNull()
        }
        return super.action(for: layer, forKey: event)
    }

    fileprivate var metrics: NativeChatViewportMetrics {
        .init(size: bounds.size, contentSize: contentSize, insets: adjustedContentInset,
              offset: contentOffset, composerBottomClearance: selectionAutoscrollBottomClearance)
    }
    var hasPendingAnimatedViewportResize: Bool {
        // UIKit can reintroduce a cell inside super.layoutSubviews(), before
        // onViewportLayout admits the parent keyboard motion. Protect that
        // same transaction without advancing the scroll owner's lifecycle.
        guard hasLaidOutViewport, let previous = lastLayoutMetrics,
              UIView.inheritedAnimationDuration > 0 else { return false }
        let current = metrics
        return current.size.width == previous.size.width
            && abs(current.viewportHeight - previous.viewportHeight) > 0.5
    }
    override func layoutSubviews() {
        defer { onContentLayoutCompleted?() }
        #if DEBUG
        if FullMotionCostProbe.enabled { FullMotionCostProbe.layouts += 1 }
        #endif
        StreamLayoutWorkProbe.hit("collection.layout")
        let previous = lastLayoutMetrics
        let presentedOffset = layer.presentation()?.bounds.origin.y
        super.layoutSubviews()
        if bounds.width > 0, bounds.height > 0 { hasLaidOutViewport = true }
        let current = metrics
        // Install first: the UIKit-only animation callback can cause another
        // layout. Neither that reentry nor offset-only scrolling is a resize.
        lastLayoutMetrics = current
        guard !deliveringViewportLayout, let previous,
              !current.hasSameLayout(as: previous) else { return }
        deliveringViewportLayout = true
        onViewportLayout?(previous, current, presentedOffset)
        deliveringViewportLayout = false
        lastLayoutMetrics = metrics
    }
}

@MainActor
final class NativeChatScrollDriver {
    let geometryEvents = PassthroughSubject<NativeChatScrollGeometry, Never>()
    // Only the UIKit animation owner receives this synchronous layout event.
    // Business geometry/phase delivery remains deferred outside layout.
    let viewportLayoutEvents = PassthroughSubject<NativeChatViewportLayoutChange, Never>()
    let userDragWillBeginEvents = PassthroughSubject<UIScrollView, Never>()
    let phaseEvents = PassthroughSubject<NativeChatScrollPhaseChange, Never>()
    let codeLayoutEvents = PassthroughSubject<[UUID: CGRect], Never>()
    private(set) weak var scrollView: UIScrollView?
    private(set) var latestGeometry: NativeChatScrollGeometry?
    private(set) var phase: NativeChatScrollPhase = .idle
    private(set) var positionIsUserOwned = false
    private(set) var initialBottomPositionPending = false
    private var initialPositionAvailable = false
    fileprivate weak var controller: NativeChatTranscriptController?
    fileprivate var target: NativeChatScrollTarget?
    fileprivate var positionCommandID: UUID?
    var followBottomContentChanges = false
    var externalViewportMotion = false {
        willSet { if newValue { controller?.cancelComposerTranscriptLift() } }
        didSet { controller?.refreshPhase() }
    }
    var positionIsBottomPinned: Bool { followBottomContentChanges && !externalViewportMotion }
    var isPinnedToBottom: Bool { positionIsBottomPinned }
    var positionHasExplicitTarget: Bool { target != nil }
    var hasActiveScrollCommand: Bool { controller?.hasActiveScrollCommand == true }
    // Navigation owns the measured landing through its outer await/validation.
    // A completed native command alone does not transfer that ownership.
    fileprivate private(set) var bottomLandingValidationID: UUID?
    func beginBottomLandingValidation() -> UUID {
        let id = UUID()
        #if DEBUG
        if !ProcessInfo.processInfo.arguments.contains("-fullMotionDisableLandingHandoff") {
            bottomLandingValidationID = id
        }
        #else
        bottomLandingValidationID = id
        #endif
        #if DEBUG
        FullMotionLandingProbe.record(["stage": "handoffBegin", "id": id.uuidString,
            "held": bottomLandingValidationID == id])
        #endif
        return id
    }
    func endBottomLandingValidation(_ id: UUID) {
        let owns = bottomLandingValidationID == id
        if owns { bottomLandingValidationID = nil }
        #if DEBUG
        FullMotionLandingProbe.record(["stage": "handoffEnd", "id": id.uuidString,
            "owned": owns, "remaining": bottomLandingValidationID?.uuidString ?? ""])
        #endif
    }
    var ownsStreamingViewportMotion: Bool { controller?.ownsStreamingViewportMotion == true }
    #if DEBUG
    func landingProbe() -> [String: Any] { controller?.landingProbe() ?? ["controller": false] }
    #endif
    func currentGeometrySnapshot() -> NativeChatScrollGeometry? {
        controller?.currentGeometrySnapshot()
    }

    func isMessageBelowViewport(_ id: UUID) -> Bool {
        controller?.isMessageBelowViewport(id) == true
    }

    func releasePosition(userOwned: Bool = false) {
        initialPositionAvailable = false
        initialBottomPositionPending = false
        target = nil; positionCommandID = nil
        followBottomContentChanges = false
        positionIsUserOwned = userOwned
        controller?.cancelCommand(reason: userOwned ? "userRelease" : "positionReleased")
    }

    var generationTransitionView: UIView? { controller?.viewIfLoaded }
    var generationTransitionSurface: UIView? { controller?.parent?.viewIfLoaded }

    /// A disclosure keeps its existing edge through self-sizing. It issues no
    /// scroll command and is released by the same request that acquired it.
    func beginRowResize(requestID: UUID, rowID: UUID, anchor: NativeChatRowResizeAnchor) -> Bool {
        controller?.beginRowResize(requestID: requestID, rowID: rowID, anchor: anchor) ?? false
    }

    func endRowResize(_ requestID: UUID) {
        guard positionCommandID == requestID, !hasActiveScrollCommand else { return }
        releasePosition()
    }

    func armBottomPin() {
        initialPositionAvailable = false
        initialBottomPositionPending = false
        controller?.cancelCommand(reason: "bottomOwnerChanged")
        positionIsUserOwned = false
        positionCommandID = nil
        target = .bottom
        followBottomContentChanges = true
    }

    func pinToBottom() {
        guard !externalViewportMotion else { armBottomPin(); return }
        scroll(to: .bottom, completion: { _ in })
    }

    /// Only the bootstrap owner can consume this readiness acknowledgment.
    /// A later send/navigation command has already cleared the pending bit.
    func finishInitialBottomPositioning(keepBottomPinned: Bool) {
        guard initialBottomPositionPending else { return }
        initialBottomPositionPending = false
        guard positionCommandID == nil else { return }
        followBottomContentChanges = keepBottomPinned
        if keepBottomPinned { target = .bottom }
        else if case .bottom? = target { target = nil }
    }

    fileprivate func beginInitialBottomPositioning(enabled: Bool) -> Bool {
        guard initialPositionAvailable else { return false }
        initialPositionAvailable = false
        initialBottomPositionPending = enabled
        positionIsUserOwned = false
        positionCommandID = nil
        followBottomContentChanges = enabled
        target = enabled ? .bottom : nil
        return true
    }

    fileprivate func beginCommand(_ target: NativeChatScrollTarget, id: UUID) {
        initialPositionAvailable = false
        initialBottomPositionPending = false
        positionIsUserOwned = false
        positionCommandID = id
        self.target = target
        followBottomContentChanges = { if case .bottom = target { return true }; return false }()
    }

    @discardableResult
    func scroll(to target: NativeChatScrollTarget, duration: TimeInterval? = nil,
                timing: NativeChatScrollTiming = .easeOut,
                completion: @escaping (Bool) -> Void = { _ in }) -> UUID {
        let id = UUID()
        initialPositionAvailable = false
        initialBottomPositionPending = false
        guard let controller else { completion(false); return id }
        controller.scroll(to: target, duration: duration, timing: timing, requestID: id, completion: completion)
        return id
    }

    func isPositioningReadingTurn(_ id: UUID) -> Bool {
        controller?.isPositioningReadingTurn(id) == true
    }

    func readingTurnOffset(for id: UUID) -> CGFloat? {
        controller?.readingTurnOffset(for: id)
    }

    func readingReturnTarget(for turnID: UUID) -> NativeChatScrollTarget? {
        controller?.readingReturnTarget(for: turnID)
    }

    func animateReadingTurn(to target: NativeChatScrollTarget, duration: TimeInterval, timing: NativeChatScrollTiming) {
        if UIAccessibility.isReduceMotionEnabled {
            scroll(to: target)
        } else {
            scroll(to: target, duration: duration, timing: timing)
        }
    }

    /// The cancellation hop carries its own UUID. It cannot release or cancel a
    /// newer command even if the task is cancelled after its completion raced.
    func scrollAndWait(to target: NativeChatScrollTarget, duration: TimeInterval? = nil,
                       timing: NativeChatScrollTiming = .easeOut) async -> Bool {
        let id = UUID()
        let completed = await withTaskCancellationHandler {
            guard !Task.isCancelled else { return false }
            return await withCheckedContinuation { continuation in
                guard !Task.isCancelled, let controller else {
                    continuation.resume(returning: false)
                    return
                }
                initialPositionAvailable = false
                initialBottomPositionPending = false
                controller.scroll(to: target, duration: duration, timing: timing, requestID: id) { success in
                    continuation.resume(returning: success)
                }
            }
        } onCancel: { [weak self] in
            Task { @MainActor [weak self] in self?.cancelScroll(requestID: id) }
        }
        return completed && !Task.isCancelled
    }

    func cancelScroll(requestID: UUID) {
        controller?.cancelCommand(requestID: requestID, reason: "taskCancelled")
    }

    fileprivate func attach(_ controller: NativeChatTranscriptController) {
        guard self.controller !== controller else { return }
        let previous = self.controller
        self.controller = nil; scrollView = nil
        latestGeometry = nil; phase = .idle
        positionIsUserOwned = false; initialBottomPositionPending = false
        positionCommandID = nil; target = nil
        followBottomContentChanges = false; externalViewportMotion = false
        previous?.cancelCommand(reason: "controllerReplaced")
        self.controller = controller
        scrollView = controller.collection
        initialPositionAvailable = true
    }

    fileprivate func detach(_ controller: NativeChatTranscriptController) {
        guard self.controller === controller else { return }
        self.controller = nil; scrollView = nil
        latestGeometry = nil; target = nil; positionCommandID = nil
        followBottomContentChanges = false; externalViewportMotion = false
        positionIsUserOwned = false; initialBottomPositionPending = false; phase = .idle
        initialPositionAvailable = false
    }

    fileprivate func publish(_ geometry: NativeChatScrollGeometry) {
        latestGeometry = geometry
        geometryEvents.send(geometry)
    }

    fileprivate func publishPhase(_ next: NativeChatScrollPhase, geometry: NativeChatScrollGeometry?) {
        guard next != phase else { return }
        let previous = phase
        phase = next
        phaseEvents.send(.init(oldPhase: previous, newPhase: next, geometry: geometry))
    }
}

/// An explicit edit owns its destination in the structural layout and subsequent
/// self-sizing. A replacement never reveals its top before aligning its bottom.
struct NativeChatMutationLanding {
    let requestID: UUID
    let sourcePublicationID: AnyHashable
    let destinationPublicationID: AnyHashable
    let scrollViewIdentity: ObjectIdentifier
    let removedID: UUID
    let targetID: UUID
    // Deletion targets a surviving row; replacement targets a newly inserted row.
    let isReplacement: Bool
    let target: NativeChatScrollTarget
    var requiresAcceptance: Bool {
        if case .bottom = target { return true }
        return isReplacement
    }
    var onRejected: @MainActor () -> Void = {}
    let isCurrent: @MainActor () -> Bool
}

private struct ComposerTranscriptLiftKey: TransactionKey {
    static let defaultValue = false
}

extension Transaction {
    var composerTranscriptLift: Bool {
        get { self[ComposerTranscriptLiftKey.self] }
        set { self[ComposerTranscriptLiftKey.self] = newValue }
    }
}

struct NativeChatTranscript: View {
    var composerTranscriptLift = false
    // Geometry-only copies retain this identity; every array mutation replaces
    // it, including subscript edits and append/remove on a copied transcript.
    var rows: [NativeChatRow] {
        didSet { rowsSnapshotID = UUID() }
    }
    private(set) var rowsSnapshotID = UUID()
    var configuration: NativeChatLayoutConfiguration
    var publicationID: AnyHashable
    var sessionID: AnyHashable
    var driver: NativeChatScrollDriver
    var hasEarlier: Bool
    var hasLater: Bool
    var initialBottom = true
    var holdsAutomaticBottomFollow = false
    // The regeneration navigator places an existing row under its transition.
    // New sends use the native one-shot entrance.
    var readingSendPlacementID: UUID?
    var readsRepliesFromStart = false
    var allowsReadingEditFollow = false
    var followsStreamingOutput = true
    var readingGestureTurnID: UUID?
    var committedReadingTurn: @MainActor () -> ChatReadingTurn? = { nil }
    var onReadingTurnReachedEnd: (NativeChatReadingEnd) -> Void = { _ in }
    var streamingTailID: UUID? = nil
    var mutationLanding: NativeChatMutationLanding?
    var composerHeightPresentation: ComposerHeightPresentation?
    var disclosureOperation: UUID?
    var debugWindow: NativeChatDebugWindow? = nil
    var onGeometry: (NativeChatScrollGeometry) -> Void = { _ in }
    var onPhase: (NativeChatScrollPhaseChange) -> Void = { _ in }
    var onCodeLayout: ([UUID: CGRect]) -> Void = { _ in }
    var onAttach: (UIScrollView) -> Void = { _ in }
    var onDetach: (UIScrollView) -> Void = { _ in }
    var onStatusBarScrollToTop: (UIScrollView) -> Void = { _ in }
    var onPageEarlier: () -> Bool = { false }
    var onPageLater: () -> Bool = { false }

    var body: some View {
        NativeChatTranscriptPresentation(input: self)
    }
}

private struct NativeChatTranscriptPresentation: View {
    let input: NativeChatTranscript
    @Environment(\.composerHeightPresentation) private var presentation

    var body: some View {
        NativeChatTranscriptBridge(input: input, composerPresentation: presentation)
            // The controller needs the interpolated footer, but its hosted
            // message text does not. Bridging the changing environment into
            // UIKit also refreshes traits and text layout in unchanged cells.
            .environment(\.composerHeightPresentation, nil)
    }
}

private struct NativeChatTranscriptBridge: UIViewControllerRepresentable {
    let input: NativeChatTranscript
    let composerPresentation: ComposerHeightPresentation?

    func makeUIViewController(context: Context) -> NativeChatTranscriptController {
        let controller = NativeChatTranscriptController(input: input)
        #if DEBUG
        controller.debugLifecycle("make")
        #endif
        return controller
    }

    func updateUIViewController(_ controller: NativeChatTranscriptController, context: Context) {
        var next = input
        next.composerTranscriptLift = context.transaction.composerTranscriptLift
        next.disclosureOperation = context.transaction.nativeChatDisclosureOperation
        if let height = composerPresentation,
           AnyHashable(height.identity.conversationID) == input.sessionID {
            next.composerHeightPresentation = height
            next.configuration.bottom = height.bottomClearance
            next.configuration.bottomFollowClearance = height.bottomFollowClearance
        }
        controller.update(next)
    }

    static func dismantleUIViewController(_ controller: NativeChatTranscriptController, coordinator: ()) {
        controller.detach()
    }
}

private struct NativeChatHeightIndex {
    var values: [CGFloat] = []
    private var tree: [CGFloat] = [0]
    mutating func reset(_ values: [CGFloat]) {
        self.values = values
        tree = Array(repeating: 0, count: values.count + 1)
        for (index, value) in values.enumerated() { add(index, value) }
    }
    private mutating func add(_ index: Int, _ delta: CGFloat) {
        var i = index + 1
        while i < tree.count { tree[i] += delta; i += i & -i }
    }
    mutating func replace(_ index: Int, _ value: CGFloat) {
        let delta = value - values[index]
        values[index] = value
        add(index, delta)
    }
    func prefix(_ count: Int) -> CGFloat {
        var i = min(count, values.count), result: CGFloat = 0
        while i > 0 { result += tree[i]; i -= i & -i }
        return result
    }
    var total: CGFloat { prefix(values.count) }
    func index(containing y: CGFloat) -> Int {
        var index = 0, step = 1, accumulated: CGFloat = 0
        while step <= values.count { step <<= 1 }
        while step > 0 {
            let next = index + step
            if next < tree.count && accumulated + tree[next] <= y {
                index = next; accumulated += tree[next]
            }
            step >>= 1
        }
        return min(index, max(0, values.count - 1))
    }
}

private struct NativeChatRowKey: Equatable {
    let id: UUID
    let revision: AnyHashable
    var markdownSlice: MarkdownViewportSlice? = nil

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.id == rhs.id && lhs.revision == rhs.revision
    }
}

private struct NativeChatFrameObservation: Equatable {
    let key: NativeChatRowKey
    let publication: AnyHashable
    let frames: [UUID: CGRect]
}

private final class NativeChatAttributes: UICollectionViewLayoutAttributes {
    var key: NativeChatRowKey?
    var measurementHostID: UUID?
    var session: UUID?
    var generation: UInt64 = 0
    override func copy(with zone: NSZone? = nil) -> Any {
        let result = super.copy(with: zone) as! NativeChatAttributes
        result.key = key; result.measurementHostID = measurementHostID
        result.session = session; result.generation = generation
        return result
    }
    override func isEqual(_ object: Any?) -> Bool {
        guard let other = object as? NativeChatAttributes else { return false }
        return key == other.key && measurementHostID == other.measurementHostID
            && session == other.session && generation == other.generation
            && super.isEqual(object)
    }
}

private final class NativeChatInvalidation: UICollectionViewLayoutInvalidationContext {
    var streamingBottomSlack: CGFloat?
    var rows: [NativeChatRowKey]?
    var configuration: NativeChatLayoutConfiguration?
    var width: CGFloat?
    var viewportHeight: CGFloat?
    var measurement: (key: NativeChatRowKey, height: CGFloat, width: CGFloat, session: UUID, generation: UInt64, hostID: UUID)?
    var preservedID: UUID?
    var consumed = false
    var structural = false
    var leadingTurnAppend: (tailID: UUID, paddingGrowth: CGFloat)?
    var bootstrapTarget: NativeChatScrollTarget?
    var mutationTarget: NativeChatScrollTarget?
}

private final class ReadingCollectionLayout: UICollectionViewLayout {
    private struct HeightEntry {
        var height: CGFloat
        var revision: AnyHashable
        var width: CGFloat
        var measured: Bool
        var hostID: UUID
    }
    private struct MeasurementHost {
        weak var cell: NativeChatCell?
        let id: UUID
    }
    private var measurementHosts: [UUID: MeasurementHost] = [:]
    private let session = UUID()
    private(set) var generation: UInt64 = 0
    private(set) var keys: [NativeChatRowKey]
    private(set) var configuration: NativeChatLayoutConfiguration
    private var indexByID: [UUID: Int] = [:]
    private var cache: [UUID: HeightEntry] = [:]
    private var heights = NativeChatHeightIndex()
    private(set) var width: CGFloat = 0
    private var viewportHeight: CGFloat = 0
    private var stretchedHeight: CGFloat?
    private(set) var holdingCompletionEdge = false
    private(set) var streamingBottomSlack: CGFloat = 0
    private var batchAnchor: (operation: UUID, id: UUID)?
    #if DEBUG
    private let recordsBatchAdjustments = NativeReadingFixtures.requestedName != nil
    private(set) var batchAdjustments: [[String: Any]] = []
    #endif
    private(set) var applyingChange = false
    var externalViewportMotion: () -> Bool = { false }
    var semanticTarget: () -> NativeChatScrollTarget? = { nil }
    var isAnimatingReadingTurn: (UUID) -> Bool = { _ in false }
    var isStreamingTail: (UUID) -> Bool = { _ in false }
    var rebaseReadingDrag: () -> Bool = { false }
    var streamMeasurementAdjustment: (UUID, CGFloat, Bool) -> (offset: CGFloat, slack: CGFloat)? = { _, _, _ in nil }
    var onInvalidated: () -> Void = {}

    init(keys: [NativeChatRowKey], configuration: NativeChatLayoutConfiguration) {
        self.keys = keys; self.configuration = configuration
        super.init()
        rebuild()
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    func beginBatch(_ operation: UUID, preserving anchor: UUID?) {
        batchAnchor = anchor.map { (operation, $0) }
        #if DEBUG
        batchAdjustments.removeAll(keepingCapacity: true)
        #endif
    }
    func endBatch(_ operation: UUID) {
        if batchAnchor?.operation == operation { batchAnchor = nil }
    }
    override class var layoutAttributesClass: AnyClass { NativeChatAttributes.self }
    override class var invalidationContextClass: AnyClass { NativeChatInvalidation.self }
    private var rowsHeight: CGFloat { max(0, heights.total - (keys.last.map { gap(after: $0) } ?? 0)) }
    private var rowTopPadding: CGFloat {
        if let id = configuration.readingTurnID, keys.first?.id == id {
            return max(configuration.top, configuration.readingTopPadding)
        }
        return configuration.top
    }
    private var naturalHeight: CGFloat { rowTopPadding + rowsHeight + configuration.bottom }
    // Keep the minimum and viewport in the same layout transaction. An outer
    // SwiftUI geometry update can otherwise shrink content before these bounds.
    var minimumHeight: CGFloat {
        max(0, viewportHeight - configuration.viewportInsets.bottom
            - (configuration.minimumIncludesTopInset ? 0 : configuration.viewportInsets.top))
    }
    private var shortTop: CGFloat {
        configuration.alignShortContentToBottom ? max(0, minimumHeight - naturalHeight) : 0
    }
    var readingTopY: CGFloat { configuration.viewportInsets.top + configuration.readingTopPadding }
    func readingOffset(for row: CGRect) -> CGFloat {
        // Place short questions below the header. Move a taller question only
        // far enough for the beginning of the reply to reach its reading area.
        let headerBottom = max(0, readingTopY - NativeChatLayoutConfiguration.readingTopMargin)
        let composerTop = viewportHeight - (collectionView?.safeAreaInsets.bottom ?? 0)
            - configuration.readingComposerHeight
        let readableHeight = max(0, composerTop - headerBottom)
        let latestReplyStart = headerBottom + readableHeight * (1 - NativeChatLayoutConfiguration.minimumReplyFraction)
        return max(row.minY - readingTopY, row.maxY + configuration.gap - latestReplyStart)
    }

    private var readingExtent: CGFloat {
        guard let id = configuration.readingTurnID, let row = frame(for: id) else { return 0 }
        // Reserve only the extent needed for this row to reach the header.
        // Growing replies consume the same space in their sizing transaction.
        return readingOffset(for: row) + viewportHeight - configuration.viewportInsets.bottom
    }
    var readingRoom: CGFloat {
        guard configuration.readingTurnID != nil else { return 0 }
        return max(0, readingExtent - max(minimumHeight, naturalHeight))
    }
    var readingContentReachesBottom: Bool {
        naturalHeight >= (configuration.readingTurnID == nil ? minimumHeight : readingExtent) - 1
    }
    var spacerFrame: CGRect {
        CGRect(x: 0, y: rowTopPadding + shortTop + rowsHeight, width: width,
               height: configuration.bottom + streamingBottomSlack + readingRoom)
    }

    private var measuredContentSize: CGSize {
        CGSize(width: width, height: max(minimumHeight, naturalHeight) + streamingBottomSlack + readingRoom)
    }
    override var collectionViewContentSize: CGSize {
        if let stretchedHeight { return CGSize(width: width, height: stretchedHeight) }
        return measuredContentSize
    }

    // Only the scroll limit is held. Report live geometry so offscreen
    // text still suspends when the reply grows beyond the viewport.
    var reportedContentSize: CGSize {
        if stretchedHeight == nil, let collectionView { return collectionView.contentSize }
        return measuredContentSize
    }

    func holdCompletionEdge() {
        guard let collectionView, let edge = offset(for: .bottom),
              collectionView.contentOffset.y >= edge - 1 else { return }
        stretchedHeight = collectionViewContentSize.height
        holdingCompletionEdge = true
    }

    func endStretchedDrag() {
        guard stretchedHeight != nil else { return }
        holdingCompletionEdge = false
        stretchedHeight = nil
        invalidateLayout()
    }

    private func gap(after key: NativeChatRowKey) -> CGFloat {
        guard let slice = key.markdownSlice, !slice.isLast else { return configuration.gap }
        return slice.sizing.gap
    }
    private func estimate(_ key: NativeChatRowKey) -> CGFloat {
        guard let slice = key.markdownSlice else { return cache[key.id]?.height ?? 240 }
        if let entry = cache[key.id], entry.revision == key.revision, abs(entry.width - width) < 0.01 {
            return entry.height
        }
        return slice.height(for: width)
    }
    private func rebuild() {
        indexByID = Dictionary(uniqueKeysWithValues: keys.enumerated().map { ($0.element.id, $0.offset) })
        heights.reset(keys.map { estimate($0) + gap(after: $0) })
    }
    private func hasCurrentHost(_ id: UUID, for key: NativeChatRowKey) -> Bool {
        guard let host = measurementHosts[key.id], host.id == id,
              let cell = host.cell else { return false }
        return cell.measurementHostID == id && cell.configuredKey == key
    }
    func isClosingReasoning(_ id: UUID) -> Bool {
        guard let cell = measurementHosts[id]?.cell, cell.configuredKey?.id == id else { return false }
        return cell.firstCollapseFit || cell.stableStreamingBottomSource == .reasoningCollapse
    }

    func isMeasured(_ key: NativeChatRowKey) -> Bool {
        guard let entry = cache[key.id] else { return false }
        return entry.measured && entry.revision == key.revision
            && abs(entry.width - width) < 0.01 && hasCurrentHost(entry.hostID, for: key)
    }
    func isMeasured(_ key: NativeChatRowKey, by hostID: UUID) -> Bool {
        guard let entry = cache[key.id], entry.hostID == hostID else { return false }
        return entry.measured && entry.revision == key.revision
            && abs(entry.width - width) < 0.01 && hasCurrentHost(hostID, for: key)
    }
    /// A recreated SwiftUI host may reset local disclosure @State. Keep its old
    /// numeric height only as an estimate until this actual host measures it.
    func bindMeasurementHost(_ cell: NativeChatCell, key: NativeChatRowKey) {
        let id = cell.measurementHostID
        if measurementHosts[key.id]?.id != id {
            if var entry = cache[key.id] { entry.measured = false; cache[key.id] = entry }
        }
        measurementHosts[key.id] = MeasurementHost(cell: cell, id: id)
    }
    func retireMeasurementHost(_ id: UUID, key: NativeChatRowKey) {
        guard measurementHosts[key.id]?.id == id else { return }
        measurementHosts[key.id] = nil
        if var entry = cache[key.id], entry.hostID == id {
            entry.measured = false; cache[key.id] = entry
        }
    }
    override func prepare() {
        super.prepare()
        if width == 0, let collectionView, collectionView.bounds.width > 0 {
            width = collectionView.bounds.width; viewportHeight = collectionView.bounds.height
            rebuild()
        }
    }
    func frame(for id: UUID) -> CGRect? {
        guard let index = indexByID[id], heights.values.indices.contains(index) else { return nil }
        return CGRect(x: 0, y: rowTopPadding + shortTop + heights.prefix(index), width: width,
                      height: heights.values[index] - gap(after: keys[index]))
    }
    override func layoutAttributesForItem(at indexPath: IndexPath) -> UICollectionViewLayoutAttributes? {
        guard keys.indices.contains(indexPath.item), let frame = frame(for: keys[indexPath.item].id) else { return nil }
        let value = NativeChatAttributes(forCellWith: indexPath)
        value.key = keys[indexPath.item]; value.session = session; value.generation = generation
        value.frame = frame
        return value
    }
    var composerMotionCoverage: CGRect?

    override func layoutAttributesForElements(in rect: CGRect) -> [UICollectionViewLayoutAttributes]? {
        let rect = composerMotionCoverage.map { rect.union($0) } ?? rect
        guard !keys.isEmpty else { return [] }
        var index = heights.index(containing: max(0, rect.minY - rowTopPadding - shortTop))
        var result: [UICollectionViewLayoutAttributes] = []
        while index < keys.count {
            guard let value = layoutAttributesForItem(at: IndexPath(item: index, section: 0)), value.frame.minY <= rect.maxY else { break }
            if value.frame.intersects(rect) { result.append(value) }
            index += 1
        }
        return result
    }
    func viewportAnchor(surviving: Set<UUID>? = nil) -> UUID? {
        guard !keys.isEmpty, let collectionView else { return nil }
        let top = collectionView.contentOffset.y + collectionView.adjustedContentInset.top
        let bottom = collectionView.bounds.maxY - collectionView.adjustedContentInset.bottom
        var index = heights.index(containing: max(0, top - rowTopPadding - shortTop))
        if index + 1 < keys.count, let frame = frame(for: keys[index].id), frame.maxY <= top { index += 1 }
        var first: UUID?
        while index < keys.count, let frame = frame(for: keys[index].id), frame.minY < bottom {
            let key = keys[index]
            if frame.maxY > top, surviving?.contains(key.id) ?? true {
                if first == nil { first = key.id }
                if isMeasured(key) { return key.id }
            }
            index += 1
        }
        return first
    }
    func offset(for target: NativeChatScrollTarget, height: CGFloat? = nil, viewport: CGFloat? = nil) -> CGFloat? {
        guard let collectionView else { return nil }
        let insets = collectionView.adjustedContentInset
        let viewport = viewport ?? collectionView.bounds.height
        let minY = -insets.top
        let maxY = max(minY, (height ?? collectionViewContentSize.height) - viewport + insets.bottom)
        switch target {
        case .top: return minY
        case .bottom: return maxY
        case let .rowBottom(id, bottomY):
            guard let frame = frame(for: id), bottomY.isFinite else { return nil }
            return min(maxY, max(minY, frame.maxY - bottomY))
        case let .readingTurn(id):
            guard configuration.readingTurnID == id, let frame = frame(for: id) else { return nil }
            return min(maxY, max(minY, readingOffset(for: frame)))
        case let .rowTop(id, topY):
            guard let frame = frame(for: id), topY.isFinite else { return nil }
            return min(maxY, max(minY, frame.minY - topY))
        case let .row(id, anchor):
            guard let frame = frame(for: id) else { return nil }
            let a = min(1, max(0, anchor.y))
            let result = frame.minY + frame.height * a - insets.top - max(0, viewport - insets.top - insets.bottom) * a
            return min(maxY, max(minY, result))
        }
    }
    override func shouldInvalidateLayout(forBoundsChange newBounds: CGRect) -> Bool {
        width > 0 && (abs(newBounds.width - width) > 0.01 || abs(newBounds.height - viewportHeight) > 0.01)
    }
    override func invalidationContext(forBoundsChange newBounds: CGRect) -> UICollectionViewLayoutInvalidationContext {
        let context = super.invalidationContext(forBoundsChange: newBounds) as! NativeChatInvalidation
        if abs(newBounds.width - width) > 0.01 { context.width = newBounds.width }
        if abs(newBounds.height - viewportHeight) > 0.01 { context.viewportHeight = newBounds.height }
        context.preservedID = viewportAnchor()
        return context
    }
    private func valid(_ attributes: NativeChatAttributes) -> Bool {
        guard let key = attributes.key, let index = indexByID[key.id] else { return false }
        return attributes.session == session && attributes.generation == generation && keys[index] == key
            && abs(attributes.size.width - width) < 0.01
    }
    override func shouldInvalidateLayout(forPreferredLayoutAttributes preferred: UICollectionViewLayoutAttributes,
                                         withOriginalAttributes original: UICollectionViewLayoutAttributes) -> Bool {
        guard let original = original as? NativeChatAttributes, let preferred = preferred as? NativeChatAttributes,
              valid(original), valid(preferred), preferred.key == original.key, let key = original.key,
              let hostID = preferred.measurementHostID, hasCurrentHost(hostID, for: key),
              preferred.size.height.isFinite, preferred.size.height > 0 else { return false }
        return !isMeasured(key) || abs(estimate(key) - preferred.size.height) > 0.5
    }
    override func invalidationContext(forPreferredLayoutAttributes preferred: UICollectionViewLayoutAttributes,
                                      withOriginalAttributes original: UICollectionViewLayoutAttributes) -> UICollectionViewLayoutInvalidationContext {
        let context = super.invalidationContext(forPreferredLayoutAttributes: preferred, withOriginalAttributes: original) as! NativeChatInvalidation
        guard let original = original as? NativeChatAttributes, let preferred = preferred as? NativeChatAttributes,
              valid(original), valid(preferred), original.key == preferred.key, let key = original.key,
              let hostID = preferred.measurementHostID, hasCurrentHost(hostID, for: key) else { return context }
        context.measurement = (key, preferred.size.height, width, session, generation, hostID)
        context.preservedID = viewportAnchor()
        return context
    }
    override func invalidateLayout(with raw: UICollectionViewLayoutInvalidationContext) {
        #if DEBUG
        let probeStart = ComposerLayoutWorkProbe.beginScope()
        defer { ComposerLayoutWorkProbe.endScope("layout", start: probeStart) }
        #endif
        guard let context = raw as? NativeChatInvalidation else { super.invalidateLayout(with: raw); return }
        let wasApplying = applyingChange; applyingChange = true
        defer { applyingChange = wasApplying }
        let oldHeight = collectionViewContentSize.height
        #if DEBUG
        let oldOffset = collectionView?.contentOffset.y ?? 0
        #endif
        let oldViewport = viewportHeight
        let oldRowOrigin = rowTopPadding + shortTop
        // UIKit can measure incoming cells before it commits the structural
        // offset adjustment. Keep that batch's surviving anchor through those
        // measurements; choosing from the half-updated viewport can select a
        // newly inserted row and lose part of the same atomic adjustment.
        let anchor = batchAnchor?.id ?? context.preservedID ?? viewportAnchor()
        let oldY = anchor.flatMap { frame(for: $0)?.minY }
        let target = semanticTarget()
        let oldTargetOffset = target.flatMap { offset(for: $0, height: oldHeight, viewport: oldViewport) }
        var changedFrom: Int?
        var changedMetrics = false
        var measuredContentChanged = false
        var sliceEstimatesChanged = false
        var needsIndexRebuild = false
        let absoluteTarget = context.bootstrapTarget ?? context.mutationTarget
        let owned = context.rows != nil || context.width != nil || context.viewportHeight != nil
            || context.measurement != nil || context.configuration != nil || absoluteTarget != nil
            || context.streamingBottomSlack != nil
        if !context.consumed {
            context.consumed = true
            let slack = context.streamingBottomSlack
                ?? ((context.structural || context.width != nil || context.viewportHeight != nil) ? 0 : nil)
            if let slack, slack != streamingBottomSlack {
                streamingBottomSlack = max(0, slack)
                changedMetrics = true
            }
            if let rows = context.rows {
                // The controller already compared the ordered row identities.
                // Content revisions keep the same indices and height estimates;
                // their accepted measurements update the existing height tree.
                if context.structural {
                    let surviving = Set(rows.map(\.id))
                    cache = cache.filter { surviving.contains($0.key) }
                    measurementHosts = measurementHosts.filter { surviving.contains($0.key) }
                    generation &+= 1
                    needsIndexRebuild = true
                }
                for key in rows where cache[key.id]?.revision != key.revision {
                    if let old = indexByID[key.id], keys[old].markdownSlice !== key.markdownSlice {
                        // A changed message or typography needs a fresh estimate even while offscreen.
                        cache[key.id] = nil
                        sliceEstimatesChanged = true
                        needsIndexRebuild = true
                        continue
                    }
                    if var entry = cache[key.id] {
                        // The old tail gains space for reactions. Include that
                        // known change in the estimate before the new bubble
                        // computes its origin. The next fit remains authoritative.
                        if let append = context.leadingTurnAppend, append.tailID == key.id,
                           entry.measured, abs(entry.width - width) < 0.01 {
                            entry.height += append.paddingGrowth
                        }
                        entry.measured = false; entry.revision = key.revision; cache[key.id] = entry
                    }
                }
                keys = rows; changedFrom = 0
            }
            if let newWidth = context.width, newWidth.isFinite, newWidth > 0, abs(newWidth - width) > 0.01 {
                width = newWidth; generation &+= 1
                cache = cache.mapValues { var value = $0; value.measured = false; return value }
                changedFrom = 0
                needsIndexRebuild = true
            }
            if let configuration = context.configuration, configuration != self.configuration {
                // The height index contains only row estimates plus inter-row
                // gaps. Composer/footer and viewport-only changes affect the
                // outer geometry, not those entries or the ID-to-index map.
                let gapChanged = configuration.gap != self.configuration.gap
                self.configuration = configuration; changedMetrics = true
                if gapChanged { changedFrom = 0 }
                #if DEBUG
                if ComposerLayoutWorkProbe.legacy { changedFrom = 0 }
                #endif
                needsIndexRebuild = needsIndexRebuild || gapChanged
            }
            if needsIndexRebuild { rebuild() }
            if let sample = context.measurement,
               sample.session == session, sample.generation == generation,
               abs(sample.width - width) < 0.01,
               let index = indexByID[sample.key.id], keys[index] == sample.key,
               hasCurrentHost(sample.hostID, for: sample.key),
               sample.height.isFinite, sample.height > 0,
               !isMeasured(sample.key) || abs(estimate(sample.key) - sample.height) > 0.5 {
                cache[sample.key.id] = HeightEntry(height: sample.height, revision: sample.key.revision, width: width, measured: true, hostID: sample.hostID)
                heights.replace(index, sample.height + gap(after: keys[index]))
                changedFrom = min(changedFrom ?? index, index)
                measuredContentChanged = true
            }
            if let height = context.viewportHeight, height.isFinite, height > 0 {
                changedMetrics = changedMetrics || abs(height - viewportHeight) > 0.01
                viewportHeight = height
            }
        }
        // Footer/minimum-height changes need new content metrics, but unchanged
        // message frames do not need item invalidation. Short bottom alignment
        // is the exception: a footer, viewport or measurement can move every
        // row, including rows preceding the measured one.
        if rowTopPadding + shortTop != oldRowOrigin { changedFrom = 0 }
        if changedFrom != nil || changedMetrics || absoluteTarget != nil {
            if context.structural || absoluteTarget != nil || changedMetrics || context.width != nil
                || (holdingCompletionEdge ? measuredContentSize.height < oldHeight : collectionView?.isTracking != true) {
                holdingCompletionEdge = false
                stretchedHeight = nil
            }
            var newHeight = collectionViewContentSize.height
            var delta: CGFloat = 0
            // The ordinary keyboard owner sees geometry after this layout pass.
            // Never preempt it on a viewport resize, even before its animation
            // flag can be set. Footer/minimum-height-only updates are also its
            // metrics, not message growth. Explicit bootstrap/mutation targets
            // are admitted separately from ordinary viewport changes.
            let mayMove = absoluteTarget != nil
                || (context.viewportHeight == nil && (context.structural || measuredContentChanged || sliceEstimatesChanged))
            if mayMove && (!externalViewportMotion() || context.structural) {
                if let absoluteTarget, let desired = offset(for: absoluteTarget), let collectionView {
                    delta = desired - collectionView.contentOffset.y
                } else if measuredContentChanged, !context.structural,
                          case let .readingTurn(id)? = target, context.measurement?.key.id == id,
                          isAnimatingReadingTurn(id) {
                    // The next display-link tick retargets the running send to the
                    // measured question. Applying its height correction here too
                    // would move the visible history backwards for one frame.
                    delta = 0
                } else if let target, let oldTargetOffset, let next = offset(for: target) {
                    delta = next - oldTargetOffset
                } else {
                    let newY = anchor.flatMap { frame(for: $0)?.minY }
                    delta = (newY ?? oldY ?? 0) - (oldY ?? newY ?? 0)
                }
            }
            if absoluteTarget == nil, !context.structural, context.viewportHeight == nil,
               context.width == nil, !changedMetrics, measuredContentChanged,
               abs(newHeight - oldHeight) > 0.5 || stretchedHeight != nil,
               let sample = context.measurement {
                let cell = measurementHosts[sample.key.id]?.cell
                let source = cell?.firstCollapseFit == true ? .reasoningCollapse : cell?.stableStreamingBottomSource
                if case .bottom? = target, let bottom = offset(for: .bottom),
                   let adjustment = streamMeasurementAdjustment(sample.key.id, bottom, source != nil) {
                    streamingBottomSlack = adjustment.slack
                    newHeight = collectionViewContentSize.height
                    // An interrupted catch-up may still be approaching the
                    // edge. A shrinking card must not first jump to that edge.
                    delta = source == .reasoningCollapse ? min(0, adjustment.offset) : adjustment.offset
                } else if target == nil, newHeight > oldHeight || stretchedHeight != nil, isStreamingTail(sample.key.id),
                          !externalViewportMotion(), let collectionView,
                          collectionView.isDragging || collectionView.isDecelerating,
                          let bottom = offset(for: .bottom, height: oldHeight),
                          collectionView.contentOffset.y > bottom + 0.5 {
                    if collectionView.isDragging && collectionView.isTracking {
                        // Once the new text covers the stretch, let the next
                        // movement scroll normally from the displayed position.
                        let edge = bottom + (measuredContentSize.height - oldHeight)
                        stretchedHeight = edge > collectionView.contentOffset.y + 0.5 && rebaseReadingDrag() ? nil : oldHeight
                    }
                    // During rebound UIKit reads the new size directly. A second
                    // size adjustment clamps the spring for a frame.
                    newHeight = oldHeight
                } else if target == nil, source == .reasoningCollapse, newHeight < oldHeight, !externalViewportMotion(),
                          let collectionView, collectionView.isDragging || collectionView.isDecelerating,
                          let oldBottom = offset(for: .bottom, height: oldHeight), let bottom = offset(for: .bottom) {
                    // UIKit applies this adjustment to the pan origin too. Keep
                    // the reading anchor while it fits, including any existing
                    // rubber band, as the disclosure shortens the document.
                    delta = min(delta, bottom - min(collectionView.contentOffset.y, oldBottom))
                }
            }
            // Skip only the lost leading margin. Keep other row corrections
            // and explicit navigation targets intact.
            if context.leadingTurnAppend != nil, absoluteTarget == nil, target == nil,
               delta < 0, oldRowOrigin > rowTopPadding + shortTop {
                delta = min(0, delta + oldRowOrigin - (rowTopPadding + shortTop))
            }
            context.contentOffsetAdjustment = CGPoint(x: 0, y: delta)
            context.contentSizeAdjustment = CGSize(width: 0, height: newHeight - oldHeight)
            if let changedFrom, !context.structural {
                context.invalidateItems(at: (changedFrom..<keys.count).map { IndexPath(item: $0, section: 0) })
            }
        } else if owned {
            context.contentOffsetAdjustment = .zero; context.contentSizeAdjustment = .zero
        }
        #if DEBUG
        ComposerLayoutWorkProbe.items(context.invalidatedItemIndexPaths?.count ?? 0)
        if !keys.isEmpty, context.invalidatedItemIndexPaths?.count == keys.count {
            ComposerLayoutWorkProbe.hit("layout.fullItemInvalidation")
        }
        #endif
        super.invalidateLayout(with: context)
        #if DEBUG
        if recordsBatchAdjustments, let batchAnchor, batchAdjustments.count < 48 {
            batchAdjustments.append([
                "operation": batchAnchor.operation.uuidString,
                "anchorID": batchAnchor.id.uuidString,
                "structural": context.structural,
                "measurementID": context.measurement?.key.id.uuidString ?? "",
                "oldAnchorDocumentY": oldY ?? 0,
                "newAnchorDocumentY": frame(for: batchAnchor.id)?.minY ?? 0,
                "oldOffsetY": oldOffset,
                "offsetYAfterInvalidation": collectionView?.contentOffset.y ?? 0,
                "adjustmentY": context.contentOffsetAdjustment.y,
                "oldContentHeight": oldHeight,
                "newContentHeight": collectionViewContentSize.height
            ])
        }
        #endif
        if owned { onInvalidated() }
    }
}

private struct NativeChatTextPlacement: Equatable {
    let key: NativeChatRowKey
    let publication: AnyHashable
    let hostID: UUID
    let cellFrame: CGRect
    let messageFrame: CGRect
}

private final class NativeChatCell: UICollectionViewCell {
    // The transcript applies viewport safe-area clearance through contentInset.
    // A row's intrinsic height must not change as it crosses that viewport edge.
    override var safeAreaInsets: UIEdgeInsets { .zero }

    var isViewportMotionActive: () -> Bool = { false }
    override func action(for layer: CALayer, forKey event: String) -> CAAction? {
        // Reappearing cells can inherit the keyboard's animation and animate
        // their own position/alpha in addition to the collection's scroll.
        // During viewport motion only the parent moves the row; hosted content
        // keeps its own animations, including the user's send animation.
        if layer === self.layer, isViewportMotionActive(),
           event == "position" || event == "bounds" || event == "opacity" {
            return NSNull()
        }
        return super.action(for: layer, forKey: event)
    }

    var sendOffset: CGFloat?
    var readingSendOffset: CGFloat?
    var didResolveSendOffset = false
    var openReasoningID: UUID?
    var firstCollapseFit = false
    var needsPostCollapseFit = false
    var stableStreamingBottomSource: NativeChatStableStreamingBottomKey.Source?
    var configuredKey: NativeChatRowKey?
    var configuredPublication: AnyHashable?
    var messageLocalFrame: CGRect?
    var textFramePublication: AnyHashable?
    var refreshedTextPlacement: NativeChatTextPlacement?
    private(set) var measurementHostID = UUID()
    #if DEBUG
    private var probeIntrinsicGeneration = 0
    private var probeLastFit: (key: NativeChatRowKey, width: CGFloat, height: CGFloat, intrinsic: Int)?
    #endif

    var disclosureMotionID: UUID?
    var isDisclosureHostCurrent: () -> Bool = { false }
    var onRetireMeasurementHost: ((UUID, NativeChatRowKey) -> Void)?
    func prepareHost(for key: NativeChatRowKey) {
        guard let previous = configuredKey, previous.id != key.id else { return }
        onRetireMeasurementHost?(measurementHostID, previous)
        disclosureMotionID = nil
        sendOffset = nil
        readingSendOffset = nil
        didResolveSendOffset = false
        measurementHostID = UUID()
        openReasoningID = nil
        firstCollapseFit = false
        needsPostCollapseFit = false
        stableStreamingBottomSource = nil
        textFramePublication = nil
        refreshedTextPlacement = nil
    }
    override func prepareForReuse() {
        disclosureMotionID = nil
        sendOffset = nil
        readingSendOffset = nil
        didResolveSendOffset = false
        if let key = configuredKey { onRetireMeasurementHost?(measurementHostID, key) }
        measurementHostID = UUID()
        openReasoningID = nil
        firstCollapseFit = false
        needsPostCollapseFit = false
        stableStreamingBottomSource = nil
        configuredKey = nil; configuredPublication = nil; messageLocalFrame = nil
        textFramePublication = nil; refreshedTextPlacement = nil
        super.prepareForReuse()
    }
    override func invalidateIntrinsicContentSize() {
        #if DEBUG
        if StreamLayoutWorkProbe.enabled { probeIntrinsicGeneration += 1; StreamLayoutWorkProbe.hit("cell.intrinsicInvalidation") }
        #endif
        if disclosureMotionID != nil, isDisclosureHostCurrent() {
            super.invalidateIntrinsicContentSize()
        } else {
            disclosureMotionID = nil
            UIView.performWithoutAnimation { super.invalidateIntrinsicContentSize() }
        }
    }
    override func preferredLayoutAttributesFitting(_ attributes: UICollectionViewLayoutAttributes) -> UICollectionViewLayoutAttributes {
        #if DEBUG
        ComposerLayoutWorkProbe.hit("cell.fit")
        #endif
        guard let attributes = attributes as? NativeChatAttributes else { return super.preferredLayoutAttributesFitting(attributes) }
        let result = attributes.copy() as! NativeChatAttributes
        guard configuredKey == attributes.key, attributes.size.width.isFinite, attributes.size.width > 0 else {
            result.key = nil // Do not label a different host's height as this revision.
            return result
        }
        StreamLayoutWorkProbe.hit("cell.fit")
        let size = contentView.systemLayoutSizeFitting(
            CGSize(width: attributes.size.width, height: UIView.layoutFittingCompressedSize.height),
            withHorizontalFittingPriority: .required, verticalFittingPriority: .fittingSizeLevel)
        #if DEBUG
        if StreamLayoutWorkProbe.enabled, let key = configuredKey {
            if let prior = probeLastFit, prior.key == key, prior.width == attributes.size.width {
                StreamLayoutWorkProbe.hit("cell.fit.sameKeyWidth")
                StreamLayoutWorkProbe.hit(abs(prior.height - size.height) <= 0.5
                    ? "cell.fit.sameKeyWidth.sameHeight" : "cell.fit.sameKeyWidth.changedHeight")
                if prior.intrinsic == probeIntrinsicGeneration {
                    StreamLayoutWorkProbe.hit("cell.fit.noIntrinsicInvalidation")
                    if abs(prior.height - size.height) > 0.5 { StreamLayoutWorkProbe.hit("cell.fit.changedHeightWithoutIntrinsicInvalidation") }
                }
            }
            probeLastFit = (key, attributes.size.width, size.height, probeIntrinsicGeneration)
        }
        #endif
        if size.height.isFinite, size.height > 0 {
            // A collapsing detail briefly shares the row with the first
            // answer or footer. Fit from the previous on-screen height,
            // then measure the settled content on disclosure completion.
            if firstCollapseFit || stableStreamingBottomSource == .reasoningCollapse,
               attributes.size.height > 0, size.height > attributes.size.height,
               abs(bounds.width - attributes.size.width) < 0.5 {
                needsPostCollapseFit = true
                result.size.height = attributes.size.height
            } else {
                result.size.height = size.height
            }
            result.measurementHostID = measurementHostID
        }
        return result
    }
}

/// Observe down/up even before UIScrollView starts dragging. This recognizer
/// never prevents, delays or cancels delivery to the pan, selection or controls.
fileprivate final class NativeChatTouchObserver: UIGestureRecognizer, UIGestureRecognizerDelegate {
    var down: () -> Void = {}
    var up: () -> Void = {}
    private var active: Set<UITouch> = []
    private(set) weak var beganTouchView: UIView?
    private(set) var beganTapCount = 0
    var hasLiveSingleContact: Bool {
        guard active.count == 1, let touch = active.first else { return false }
        switch touch.phase {
        case .began, .moved, .stationary: return true
        case .ended, .cancelled: return false
        @unknown default: return false
        }
    }
    override init(target: Any?, action: Selector?) {
        super.init(target: target, action: action)
        cancelsTouchesInView = false; delaysTouchesBegan = false; delaysTouchesEnded = false
        delegate = self
    }
    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        let first = active.isEmpty; active.formUnion(touches)

        // Keep the initial target, since UIKit can retarget an animated touch.
        // Multiple contacts retain UIKit's original arbitration rules.
        beganTouchView = first && touches.count == 1 ? touches.first?.view : nil
        beganTapCount = first && touches.count == 1 ? (touches.first?.tapCount ?? 0) : 0
        if first { down(); state = .began } else { state = .changed }
    }
    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) { state = .changed }
    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
        active.subtract(touches)

        if active.isEmpty { beganTouchView = nil; beganTapCount = 0; up(); state = .ended }
    }
    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) {
        beganTouchView = nil; beganTapCount = 0; active.removeAll(); up(); state = .cancelled
    }
    override func reset() {
        beganTouchView = nil; beganTapCount = 0
        super.reset(); active.removeAll()

    }
    override func canPrevent(_ preventedGestureRecognizer: UIGestureRecognizer) -> Bool { false }
    override func canBePrevented(by preventingGestureRecognizer: UIGestureRecognizer) -> Bool { false }
    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool { true }
}

#if DEBUG
@MainActor
private enum NativeChatLifecycleDiagnostics {
    private static let enabled = NativeReadingFixtures.requestedName != nil
        || ProcessInfo.processInfo.arguments.contains("-nativeChatLifecycleDiagnostics")
    private static var count = 0
    static func emit(_ message: @autoclosure () -> String) {
        guard enabled, count < 160 else { return }
        count += 1
        print("NATIVE_CHAT_LIFECYCLE seq=\(count) " + message())
    }
}
#endif

// UIKit can retain pending SwiftUI transactions after dismantling the controller.
// End this content's lifetime at its root so those transactions cannot rebuild
// the outgoing message subtree while the next conversation is mounting.
@MainActor
@Observable
private final class NativeChatHostedContentLifetime {
    var isActive = true
}

private struct NativeChatHostedContent: View {
    let lifetime: NativeChatHostedContentLifetime
    let content: AnyView

    var body: some View {
        if lifetime.isActive { content }
    }
}

@MainActor
final class NativeChatTranscriptController: UIViewController, UICollectionViewDataSource, UICollectionViewDelegate {
    fileprivate let collection: NativeChatCollectionView
    fileprivate var hasActiveScrollCommand: Bool { command != nil }
    private let layout: ReadingCollectionLayout
    private var input: NativeChatTranscript
    private var rows: [NativeChatRow]
    private var rowByID: [UUID: NativeChatRow]
    private var installedRowsSnapshotID: UUID
    private var validatedRowsSnapshotID: UUID?
    private var pendingInput: NativeChatTranscript?
    private var batchID: UUID?
    private var visible = false
    private var detached = false
    private let hostedContentLifetime = NativeChatHostedContentLifetime()
    private var bootstrapped = false
    private var attachmentActivated = false
    private var attachmentReady = false
    private var attachmentTask: Task<Void, Never>?
    // One visual translation on the displayed message cells. The collection's
    // bounds, keyboard and system edge effect keep their normal layout.
    private static let liftKey = "mocca.editTextLift"
    private struct EditLift {
        let id = UUID()
        let begin = CACurrentMediaTime()
        let distance: CGFloat
        let frameRateRange: CAFrameRateRange?
        static let duration = 0.18
    }
    static var composerEditDuration: TimeInterval { EditLift.duration }
    private var editLift: EditLift?
    private var consumedComposerInputEdit: UUID?
    private var touching = false
    private var userGesture = false
    private var defersKeyboardInset = false
    private var pendingReadingPlacementID: UUID?
    private var readingEndReached: NativeChatReadingEnd?
    private struct CompletionEdge {
        let offset: CGFloat
        // The existing short-reply allowance also applies to composer edits.
        // For a long reply, only the next keyboard opening can use the old edge.
        let keyboardViewport: CGSize?
    }
    private var readingEdgeBeforeCompletion: CompletionEdge?
    private var readingDragStartY: CGFloat = 0
    private var lastReadingPanY: CGFloat = 0
    private var readingPanTowardLatest = false
    private var previousOffset: CGFloat = 0
    private var emissionScheduled = false
    private var needsTextCoverageCheck = false
    private var refreshingTextCoverage = false
    private var pendingCodeFrames: [UUID: CGRect] = [:]
    private var scheduledPage: Task<Void, Never>?
    private var requestedPagePublication: AnyHashable?
    private var animator: UIViewPropertyAnimator?
    private var nativeAnimatedCommandID: UUID?
    private var command: (id: UUID, target: NativeChatScrollTarget, completion: (Bool) -> Void, animationFinished: Bool)?
    #if DEBUG
    private var lastBatch: [String: Any]?
    private var sendOriginEvents: [[String: Any]] = []
    private var eventSequence: UInt64 = 0
    private var droppedEventCount = 0
    private var didLogFirstLayout = false

    fileprivate func debugLifecycle(_ event: String, next: NativeChatTranscript? = nil,
                                    detail: String = "") {
        func identity(_ value: AnyObject?) -> String {
            value.map { String(describing: ObjectIdentifier($0)) } ?? "nil"
        }
        func window(_ value: NativeChatDebugWindow?) -> String {
            value.map { "\($0.start):\($0.end)/\($0.total)" } ?? "nil"
        }
        NativeChatLifecycleDiagnostics.emit(
            "event=\(event) self=\(identity(self)) driver=\(identity(input.driver))"
                + " owner=\(identity(input.driver.controller)) session=\(input.sessionID)"
                + " debugWindow=\(window(input.debugWindow)) loaded=\(isViewLoaded)"
                + " detached=\(detached) bootstrapped=\(bootstrapped) initialBottom=\(input.initialBottom)"
                + " initialPending=\(input.driver.initialBottomPositionPending)"
                + " followsBottom=\(input.driver.followBottomContentChanges)"
                + " width=\(collection.bounds.width) height=\(collection.bounds.height)"
                + " offsetY=\(collection.contentOffset.y)"
                + " nextDriver=\(identity(next?.driver)) nextOwner=\(identity(next?.driver.controller))"
                + " nextSession=\(next.map { String(describing: $0.sessionID) } ?? "nil")"
                + " nextDebugWindow=\(window(next?.debugWindow)) \(detail)"
        )
    }
    #endif

    init(input: NativeChatTranscript) {
        var initial = input
        // A new controller cannot inherit an edit accepted by an old one.
        initial.mutationLanding = nil
        self.input = initial; rows = input.rows
        pendingReadingPlacementID = input.readingSendPlacementID
        installedRowsSnapshotID = input.rowsSnapshotID
        rowByID = Dictionary(input.rows.map { ($0.id, $0) }, uniquingKeysWith: { _, new in new })
        layout = ReadingCollectionLayout(keys: input.rows.map { .init(id: $0.id, revision: $0.revision, markdownSlice: $0.markdownSlice) }, configuration: input.configuration)
        collection = NativeChatCollectionView(frame: .zero, collectionViewLayout: layout)
        super.init(nibName: nil, bundle: nil)
        layout.externalViewportMotion = { [weak self] in self.map { $0.input.driver.controller !== $0 || $0.input.driver.externalViewportMotion } ?? true }
        layout.semanticTarget = { [weak self] in
            guard let self, self.input.driver.controller === self else { return nil }
            if self.input.driver.externalViewportMotion { return nil }
            if let landing = self.input.mutationLanding,
               landing.isCurrent(),
               landing.destinationPublicationID == self.input.publicationID,
               landing.scrollViewIdentity == ObjectIdentifier(self.collection),
               self.command == nil, !self.touching, !self.userGesture,
               !self.collection.isTracking, !self.collection.isDragging,
               !self.collection.isDecelerating {
                // The accepted structural target also owns its self-sizing
                // measurements until Root acknowledges completion (or takes
                // over deletion). No surviving row may steal the edit's edge.
                return landing.target
            }
            if let id = self.input.configuration.readingTurnID, self.command == nil,
               !self.userGesture, !self.touching, let row = self.layout.frame(for: id),
               abs(self.layout.readingOffset(for: row) - self.collection.contentOffset.y) <= 1 {
                // A previous reply may still grow above a newly queued batch.
                // Preserve the question only while the reader is at that row.
                return .readingTurn(id)
            }
            if self.input.driver.followBottomContentChanges {
                // The incoming rows and their send owner arrive together.
                // Do not let a retained idle bottom pin consume estimated
                // append heights before Root's send handoff has run. Explicit
                // commands keep their UUID and their own measured target.
                if self.input.holdsAutomaticBottomFollow,
                   self.input.driver.positionCommandID == nil { return nil }
                return .bottom
            }
            return self.input.driver.target
        }
        layout.isAnimatingReadingTurn = { [weak self] id in
            guard let self, self.sendScrollLink != nil,
                  case let .readingTurn(activeID)? = self.command?.target else { return false }
            return activeID == id
        }
        layout.isStreamingTail = { [weak self] in self?.input.streamingTailID == $0 }
        layout.rebaseReadingDrag = { [weak self] in
            guard let self, self.userGesture, self.input.readsRepliesFromStart else { return false }
            let pan = self.collection.panGestureRecognizer
            guard pan.state == .changed, pan.numberOfTouches == 1 else { return false }
            // Discard only the distance absorbed by rubber-banding. Keep the
            // direction sample in the same coordinates without moving the view.
            var travel = pan.translation(in: self.collection)
            travel.y = self.readingDragStartY - self.collection.contentOffset.y
            pan.setTranslation(travel, in: self.collection)
            self.lastReadingPanY = travel.y
            return true
        }
        layout.streamMeasurementAdjustment = { [weak self] tail, destination, stableBottom in
            self?.prepareStreamMeasurement(tail: tail, destination: destination, stableBottom: stableBottom)
        }
        layout.onInvalidated = { [weak self] in
            self?.needsTextCoverageCheck = true
            self?.scheduleEmission()
        }
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .clear; collection.backgroundColor = .clear
        collection.translatesAutoresizingMaskIntoConstraints = false
        collection.contentInsetAdjustmentBehavior = .never
        collection.contentInset = input.configuration.viewportInsets
        collection.alwaysBounceVertical = true
        collection.keyboardDismissMode = .interactive
        collection.selfSizingInvalidation = .enabledIncludingConstraints
        if #available(iOS 26.0, *) {
            collection.topEdgeEffect.style = .soft
        }
        collection.dataSource = self; collection.delegate = self
        collection.onContentLayoutCompleted = { [weak self] in
            guard let self else { return }
            self.flushPendingStreamMotion()
            guard self.needsTextCoverageCheck else { return }
            self.scheduleEmission()
        }
        collection.onViewportLayout = { [weak self] previous, current, presentedOffset in
            guard let self, !self.detached, self.attachmentReady,
                  self.input.driver.controller === self else { return }
            let presentation = self.input.composerHeightPresentation
            let edit = presentation?.inputEdit
            let isEditedHeight = edit != nil && edit?.id != self.consumedComposerInputEdit
                && abs(current.composerBottomClearance - previous.composerBottomClearance) > 0.5
                && presentation.map { abs($0.bottomClearance - current.composerBottomClearance) <= 0.5 } == true
            if isEditedHeight { self.consumedComposerInputEdit = edit?.id }
            if self.readingEndReached != nil, current.size.width == previous.size.width,
               abs(current.insets.bottom - self.layout.configuration.viewportInsets.bottom) <= 0.5,
               abs(current.viewportHeight - previous.viewportHeight) > 80 {
                // Keep the finger's measured arrival while its bounce settles.
                // The keyboard may have moved the edge before idle is delivered.
                self.readingEndReached?.keyboardOpened = current.viewportHeight < previous.viewportHeight
            }
            self.input.driver.viewportLayoutEvents.send(.init(
                scrollView: self.collection, publicationID: self.input.publicationID,
                sessionID: self.input.sessionID, previous: previous, current: current,
                presentedOffsetBeforeLayout: presentedOffset,
                readingKeyboardOffset: self.readingKeyboardOffset(from: previous, to: current, editedHeight: isEditedHeight),
                composerTranscriptLift: isEditedHeight))
            if self.readingEdgeBeforeCompletion?.keyboardViewport != nil,
               current.size != previous.size || current.insets != previous.insets {
                self.readingEdgeBeforeCompletion = nil
            }
            self.updateStreamMotion(previous: previous, current: current)
        }
        collection.register(NativeChatCell.self, forCellWithReuseIdentifier: "native-chat")
        collection.accessibilityIdentifier = "nativeChat.transcript"

        collection.onAnimatedTouchHitTest = { [weak self] in
            guard let self, self.editLift != nil,
                  self.input.driver.controller === self else { return }
            // Hit testing can visit this surface while a sibling composer
            // ultimately receives the touch. Only the touch observer owns a
            // persistent down/up state; this preflight guard is scoped.
            let wasTouching = self.touching
            self.touching = true
            defer { self.touching = wasTouching }
            self.cancelComposerTranscriptLift()
        }
        collection.onSelectionAutoscrollBegan = { [weak self] in
            guard let self, !self.detached, self.input.driver.controller === self else { return }
            self.cancelHostedDisclosureMotions()
            self.input.mutationLanding = nil
            self.input.driver.releasePosition(userOwned: true)
            self.refreshPhase()
        }
        collection.onSelectionAutoscrollEnded = { [weak self] in self?.refreshPhase() }
        view.addSubview(collection)
        NSLayoutConstraint.activate([
            collection.leadingAnchor.constraint(equalTo: view.leadingAnchor), collection.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            collection.topAnchor.constraint(equalTo: view.topAnchor), collection.bottomAnchor.constraint(equalTo: view.bottomAnchor)
        ])
        let touch = NativeChatTouchObserver(target: nil, action: nil)
        touch.down = { [weak self] in
            guard let self, self.input.driver.controller === self else { return }
            self.input.mutationLanding = nil
            self.cancelComposerTranscriptLift()
            self.touching = true
            // A touch cancels an active scroll immediately. A plain tap (such
            // as keyboard dismissal) does not take over the reading position;
            // the actual pan delegate and stream pause retain that ownership.
            if self.command != nil { self.input.driver.releasePosition(userOwned: true) }
            self.refreshPhase()
        }
        touch.up = { [weak self] in self?.touching = false; self?.refreshPhase() }
        collection.transcriptTouchObserver = touch
        collection.addGestureRecognizer(touch)
    }

    private func activateMountedAttachment() {
        // SwiftUI may load a temporary controller only to measure the view.
        // It must never replace the mounted surface's shared driver binding.
        // Activation is one-shot so an outgoing surface cannot reclaim it.
        guard !detached, !attachmentActivated, viewIfLoaded?.window != nil else { return }
        attachmentActivated = true
        #if DEBUG
        debugLifecycle("mounted.beforeAttach")
        #endif
        input.driver.attach(self)
        #if DEBUG
        debugLifecycle("mounted.afterAttach")
        #endif
        attachmentTask = Task { @MainActor [weak self] in
            await Task.yield()
            guard let self, !Task.isCancelled, !self.detached,
                  self.input.driver.controller === self else { return }
            #if DEBUG
            FullMotionProbe.shared.tailFrame = { [weak self] in
                guard let self, let tail = self.rows.last(where: \.isMessage) else { return nil }
                return self.layout.frame(for: tail.id)
            }
            if StreamOcclusionProbe.enabled {
                FullMotionProbe.shared.occlusionState = { [weak self] in
                    guard let self, let tail = self.rows.last(where: \.isMessage),
                          let frame = self.layout.frame(for: tail.id) else { return [:] }
                    let scroll = self.collection
                    let shown = scroll.layer.presentation()?.bounds.origin.y ?? scroll.contentOffset.y
                    let origin = scroll.convert(scroll.bounds.origin, to: nil)
                    let composer = StreamOcclusionProbe.composerFrame
                    let tailEnd = origin.y + frame.maxY - shown
                    return ["wallTime": Date().timeIntervalSince1970,
                            "composerTop": composer.minY, "composerHeight": composer.height,
                            "viewportTop": origin.y, "tailEndWindow": tailEnd,
                            "tailOverComposer": max(0, tailEnd - composer.minY),
                            "paddingBottom": self.input.configuration.bottom,
                            "bottomTarget": self.layout.offset(for: .bottom) ?? -999,
                            "tailMeasured": self.layout.isMeasured(.init(id: tail.id, revision: tail.revision)),
                            "bottomPinned": self.input.driver.positionIsBottomPinned,
                            "externalMotion": self.input.driver.externalViewportMotion,
                            "commandActive": self.command != nil,
                            "holdsFollow": self.input.holdsAutomaticBottomFollow,
                            "disclosureActive": self.input.disclosureOperation != nil,
                            "pendingDestination": self.pendingStreamDestination ?? -999]
                }
            }
            FullMotionProbe.attach(self.collection)
            #endif
            self.input.onAttach(self.collection)
            self.attachmentReady = true
            self.attachmentTask = nil
            self.scheduleEmission()
        }
    }
    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        if input.configuration.reconcilesContainerWidth,
           layout.width > 0, collection.bounds.width > 0,
           abs(layout.width - collection.bounds.width) > 0.01 {
            // Reuse the ordinary width invalidation and its reading anchor.
            // Keep the mounted cells/hosts; do not reload the conversation.
            let context = layout.invalidationContext(forBoundsChange: collection.bounds)
            layout.invalidateLayout(with: context)
        }
        activateMountedAttachment()
        #if DEBUG
        if !didLogFirstLayout {
            didLogFirstLayout = true
            debugLifecycle("firstLayout")
        }
        #endif
        bootstrapMountedPositionIfNeeded()
        scheduleEmission()
    }
    private func bootstrapMountedPositionIfNeeded() {
        if !bootstrapped, attachmentActivated, input.driver.controller === self,
           collection.bounds.width > 0, collection.bounds.height > 0 {
            bootstrapped = true
            // A business command or touch may win ownership before first layout.
            // Bootstrap must not reclaim the position from that newer owner.
            let ownsBootstrap = input.driver.controller === self
                && input.driver.beginInitialBottomPositioning(enabled: input.initialBottom)
            #if DEBUG
            debugLifecycle("bootstrapDecision", detail: "ownsBootstrap=\(ownsBootstrap)")
            #endif
            collection.layoutIfNeeded() // Initial bootstrap only, never paging/content updates.
            if ownsBootstrap {
                let context = NativeChatInvalidation()
                context.bootstrapTarget = input.initialBottom ? .bottom : .top
                layout.invalidateLayout(with: context)
            }
        }
    }
    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        visible = true
        activateMountedAttachment()
        bootstrapMountedPositionIfNeeded()
        scheduleEmission()
    }
    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated); visible = false
        DrawerTextSelectionInteractionGate.cancelAutoscroll(in: collection)
        input.mutationLanding = nil
        scheduledPage?.cancel(); scheduledPage = nil
    }
    func detach() {
        #if DEBUG
        debugLifecycle("detach.before")
        #endif
        guard !detached else { return }
        detached = true; visible = false
        DrawerTextSelectionInteractionGate.cancelAutoscroll(in: collection)
        cancelHostedDisclosureMotions()
        collection.onViewportLayout = nil
        collection.onContentLayoutCompleted = nil
        collection.onAnimatedTouchHitTest = nil
        needsTextCoverageCheck = false
        attachmentTask?.cancel(); attachmentTask = nil; attachmentReady = false
        scheduledPage?.cancel(); scheduledPage = nil; pendingInput = nil
        cancelCommand(reason: "detached")
        input.driver.detach(self)
        hostedContentLifetime.isActive = false
        #if DEBUG
        debugLifecycle("detach.after")
        #endif
        let onDetach = input.onDetach, scrollView = collection
        Task { @MainActor in await Task.yield(); onDetach(scrollView) }
    }

    func update(_ next: NativeChatTranscript) {
        #if DEBUG
        let probeStart = ComposerLayoutWorkProbe.beginScope()
        defer { ComposerLayoutWorkProbe.endScope("controller", start: probeStart) }
        #endif
        #if DEBUG
        if input.driver !== next.driver || input.driver.controller !== self
            || next.driver.controller !== self {
            debugLifecycle("update.ownerMismatch", next: next,
                           detail: "driverChanged=\(input.driver !== next.driver)")
        }
        #endif
        guard !detached else { return }
        // A conversation's surface is keyed by its session in RootView. Refuse
        // to apply stale/new-session rows to this outgoing controller.
        guard next.sessionID == input.sessionID else { return }
        let unchangedRows = next.rowsSnapshotID == installedRowsSnapshotID
            || next.rowsSnapshotID == validatedRowsSnapshotID
        let newIDs = unchangedRows ? [] : next.rows.map(\.id), newSet = Set(newIDs)
        guard newSet.count == newIDs.count else { return }
        // A keyboard inset can arrive with the previous rows after a successful
        // send. Shrinking the old scroll range would pull the text down before
        // the question can move up. The incoming turn carries current insets.
        if next.configuration.viewportInsets.bottom < input.configuration.viewportInsets.bottom,
           next.publicationID == input.publicationID,
           let committed = next.committedReadingTurn(),
           next.sessionID == AnyHashable(committed.conversationID),
           committed.firstMessageID != next.readingSendPlacementID,
           rowByID[committed.firstMessageID] == nil, !newSet.contains(committed.firstMessageID) {
            return
        }
        if batchID != nil { pendingInput = next; return }
        let navigationTakesReadingTurn = next.configuration.readingTurnID != nil
            && next.readingSendPlacementID == nil && input.readingSendPlacementID != nil
        if next.configuration.readingTurnID != input.configuration.readingTurnID || navigationTakesReadingTurn {
            pendingReadingPlacementID = next.readingSendPlacementID
            readingEndReached = nil
            if next.configuration.readingTurnID != nil {
                input.driver.releasePosition()
                stopStreamMotion(reason: "readingTurn", preserveVisible: true)
            } else if case .readingTurn? = command?.target {
                cancelCommand(reason: "readingTurnEnded")
            }
        }
        let oldRows = rows
        let oldIDs = unchangedRows ? [] : oldRows.map(\.id)
        let oldSet = Set(oldIDs)
        let structural = oldIDs != newIDs
        // During a keyboard dismissal UIKit applies the scroll offset before
        // the old cells finish moving. Without that transition (for example,
        // a hardware keyboard), both sides must keep their ordinary anchor.
        let appendingAfterLeadingTurn = structural && next.readsRepliesFromStart
            && input.configuration.viewportInsets.bottom - next.configuration.viewportInsets.bottom > 80
            && input.configuration.readingTopPadding > next.configuration.top
            && input.readingSendPlacementID != nil && input.readingSendPlacementID == oldIDs.first
            && newIDs.count > oldIDs.count && next.readingSendPlacementID == newIDs[oldIDs.count]
            && newIDs.starts(with: oldIDs)
        if structural || next.disclosureOperation != nil {
            stopStreamMotion(reason: "input-owner-change", preserveVisible: false)
        }
        let changed: Set<UUID> = unchangedRows ? [] : Set(next.rows.compactMap { row -> UUID? in
            rowByID[row.id]?.revision == row.revision ? nil : row.id
        })
        // The first frame of a new height target can still have the old
        // metrics. Remember its validated keys even when that frame is a no-op;
        // the next interpolation frame must not compare every message again.
        // Content adoption below still uses the installed snapshot identity.
        validatedRowsSnapshotID = !structural && changed.isEmpty ? next.rowsSnapshotID : nil
        let contextChanged = next.publicationID != input.publicationID
        let metricsChanged = next.configuration != input.configuration
        var unchangedConfiguration = next.configuration
        unchangedConfiguration.bottom = input.configuration.bottom
        unchangedConfiguration.bottomFollowClearance = input.configuration.bottomFollowClearance
        // Finishing can add text and actions while the old edge is rebounding.
        // This gesture must not hand off to bottom follow after the stream ends.
        if !next.followsStreamingOutput, let tail = input.streamingTailID, next.streamingTailID == nil,
           !structural, !next.hasLater, next.rows.last(where: \.isMessage)?.id == tail {
            readingEndReached = nil
            readingPanTowardLatest = false
            if command == nil, !input.driver.externalViewportMotion,
               collection.isDragging || collection.isDecelerating {
                layout.holdCompletionEdge()
            }
        }
        let sameReadingTurn = next.allowsReadingEditFollow && next.readingSendPlacementID != nil
            && next.readingSendPlacementID == input.readingSendPlacementID
        // The final actions can move the edge of a reply the reader just
        // reached. Recording that edge never scrolls or resumes stream follow.
        if !sameReadingTurn || structural || !changed.isEmpty || next.hasLater || next.disclosureOperation != nil {
            readingEdgeBeforeCompletion = nil
        }
        if sameReadingTurn, let tailID = input.streamingTailID, next.streamingTailID == nil,
           !structural, !next.hasLater, next.disclosureOperation == nil, changed.contains(tailID),
           command == nil, pendingReadingPlacementID == nil, !input.driver.externalViewportMotion,
           let tail = rowByID[tailID], layout.isMeasured(.init(id: tailID, revision: tail.revision)),
           let edge = layout.offset(for: .bottom) {
            let resting = !touching && !userGesture && !collection.isTracking
                && !collection.isDragging && !collection.isDecelerating
                && abs(collection.contentOffset.y - edge) <= 1
            // A completion during rebound can hold the pre-footer edge. Use it
            // only if the reader settles back at that very same position.
            let returning = layout.holdingCompletionEdge && !next.followsStreamingOutput
                && collection.contentOffset.y >= edge - 1 && layout.readingRoom == 0
            if resting || returning {
                readingEdgeBeforeCompletion = CompletionEdge(
                    offset: edge, keyboardViewport: layout.readingRoom > 0 ? nil : collection.bounds.size
                )
            }
        }
        let edit = next.composerHeightPresentation?.inputEdit
        let newEdit = edit != nil && edit?.id != input.composerHeightPresentation?.inputEdit?.id
        let isReadingEdit = sameReadingTurn && (next.composerTranscriptLift || newEdit)
        // Attachment edits resize both the footer and the one-line reading
        // guide. Compare the other metrics, then lay out with the new guide.
        if isReadingEdit, next.configuration.bottom != input.configuration.bottom {
            unchangedConfiguration.readingComposerHeight = input.configuration.readingComposerHeight
        }
        let followsComposerHeight = next.composerHeightPresentation != nil && metricsChanged
            && unchangedConfiguration == input.configuration
            && !structural && changed.isEmpty && !contextChanged
            && next.streamingTailID == nil && command == nil && input.driver.positionCommandID == nil
            && !input.driver.initialBottomPositionPending && !input.driver.hasActiveScrollCommand
            && !touching && !userGesture && !collection.isTracking
            && !collection.isDragging && !collection.isDecelerating && collection.window != nil
            && canFollowComposerEdit(next, isReadingEdit: isReadingEdit)

        // An edit can retarget this same motion. Other publications and owners
        // take the current displayed position before changing their geometry.
        if editLift != nil,
           structural || !changed.isEmpty || contextChanged || next.disclosureOperation != nil
            || next.streamingTailID != nil || (next.holdsAutomaticBottomFollow && !sameReadingTurn)
            || (metricsChanged && (!followsComposerHeight || !next.composerTranscriptLift)) {
            cancelComposerTranscriptLift()
        }
        let liftOrigin = collection.contentOffset.y
        StreamLayoutWorkProbe.hit(structural || !changed.isEmpty || contextChanged || metricsChanged ? "controller.changedInput" : "controller.unchangedInput")
        let anchor = layout.viewportAnchor(surviving: unchangedRows ? nil : newSet)
        let mutationLanding = next.mutationLanding.flatMap { landing -> NativeChatMutationLanding? in
            guard structural, landing.isCurrent(), landing.sourcePublicationID == input.publicationID,
                  landing.destinationPublicationID == next.publicationID,
                  landing.scrollViewIdentity == ObjectIdentifier(collection),
                  input.driver === next.driver, input.driver.controller === self,
                  oldSet.contains(landing.removedID), !newSet.contains(landing.removedID),
                  oldSet.contains(landing.targetID) != landing.isReplacement,
                  newSet.contains(landing.targetID),
                  command == nil, !input.driver.externalViewportMotion,
                  !touching, !userGesture, !collection.isTracking,
                  !collection.isDragging, !collection.isDecelerating else { return nil }
            return landing
        }
        let continuingMutationLanding = next.mutationLanding.flatMap { landing -> NativeChatMutationLanding? in
            guard !structural, let accepted = input.mutationLanding,
                  accepted.isCurrent(), landing.isCurrent(),
                  landing.requestID == accepted.requestID,
                  landing.targetID == accepted.targetID,
                  landing.destinationPublicationID == accepted.destinationPublicationID,
                  next.publicationID == accepted.destinationPublicationID,
                  input.driver === next.driver, input.driver.controller === self,
                  !input.driver.externalViewportMotion,
                  command == nil, !touching, !userGesture,
                  !collection.isTracking, !collection.isDragging,
                  !collection.isDecelerating else { return nil }
            return accepted
        }
        if let hint = next.mutationLanding, hint.requiresAcceptance,
           mutationLanding == nil, continuingMutationLanding == nil {
            // A coalesced publication or a new gesture can supersede admission.
            // Keep the model edit, but never strand its outer positioning lease.
            Task { @MainActor in
                if hint.isCurrent() { hint.onRejected() }
            }
        }
        #if DEBUG
        let oldAnchorFrame = anchor.flatMap { layout.frame(for: $0) }
        let oldOffset = collection.contentOffset.y
        #endif
        #if DEBUG
        if structural || !changed.isEmpty || contextChanged || metricsChanged {
            recordEvent("inputWillUpdate", extra: [
                "incomingPublication": String(describing: next.publicationID),
                "incomingRowIDs": next.rows.filter(\.isMessage).map { $0.id.uuidString },
                "structural": structural
            ])
        }
        #endif
        #if DEBUG
        FullMotionProbe.shared.streaming = next.streamingTailID != nil
        FullMotionCostProbe.input(next.streamingTailID)
        #endif
        input = next
        // Never adopt an unvalidated hint from a later update. Removal of the
        // same Root request, publication change, touch or another command ends
        // this ownership without a timer or an independently retained task.
        input.mutationLanding = mutationLanding ?? continuingMutationLanding
        if requestedPagePublication != next.publicationID { requestedPagePublication = nil }
        guard structural || !changed.isEmpty || contextChanged || metricsChanged else { return }
        let context = NativeChatInvalidation()
        // Ordered IDs and revisions have already been checked above. A frame
        // that only changes bottom spacing must not resend the identical keys
        // through the layout's per-row cache reconciliation.
        if structural || !changed.isEmpty || contextChanged {
            context.rows = next.rows.map { .init(id: $0.id, revision: $0.revision, markdownSlice: $0.markdownSlice) }
        }
        context.configuration = next.configuration
        context.structural = structural; context.preservedID = anchor
        if appendingAfterLeadingTurn, let tail = oldRows.last {
            let growth = next.rows[oldRows.count - 1].historyPadding - tail.historyPadding
            context.leadingTurnAppend = (tail.id, max(0, growth))
        }
        context.mutationTarget = mutationLanding?.target
        let applyData = {
            guard self.installedRowsSnapshotID != next.rowsSnapshotID else { return }
            self.rows = next.rows
            self.rowByID = Dictionary(next.rows.map { ($0.id, $0) }, uniquingKeysWith: { _, new in new })
            self.installedRowsSnapshotID = next.rowsSnapshotID
        }
        // Extending the scroll range under a bottom bounce can convert its
        // remaining velocity into a jump. Keep the old edge until UIKit lets
        // go, only for an already measured, completed tail with no reading room.
        defersKeyboardInset = !structural && changed.isEmpty && !contextChanged && shouldDeferKeyboardInset()
        // Opening the keyboard consumes the temporary reading room. Give the
        // collection its larger bottom inset before the shorter content size
        // can clamp the reader's offset against the old inset.
        if !defersKeyboardInset, next.configuration.readingTurnID != nil,
           next.configuration.viewportInsets.bottom > collection.contentInset.bottom {
            var insets = collection.contentInset
            insets.bottom = next.configuration.viewportInsets.bottom
            collection.contentInset = insets
        }
        if structural {
            let operation = UUID(); batchID = operation
            layout.beginBatch(operation, preserving: anchor)
            // Normal transcript edits preserve common-ID order. A rare reorder
            // is expressed as delete+insert for those rows, with ID-keyed cache.
            let sameOrder = oldIDs.filter(newSet.contains) == newIDs.filter(oldSet.contains)
            // A surviving row can change height when its role changes from
            // the tail to an earlier message. Install that same revision in
            // the insertion transaction, not in the later batch completion.
            // Match by identity: UIKit's existing index paths still describe
            // the old snapshot until it commits the structural update.
            let survivingCells = sameOrder ? collection.visibleCells.compactMap {
                ($0 as? NativeChatCell).flatMap { cell in
                    cell.configuredKey.map { (cell, $0.id) }
                }
            } : []
            let deletes = oldIDs.enumerated().compactMap { index, id in (!newSet.contains(id) || !sameOrder) ? IndexPath(item: index, section: 0) : nil }
            let inserts = newIDs.enumerated().compactMap { index, id in (!oldSet.contains(id) || !sameOrder) ? IndexPath(item: index, section: 0) : nil }
            UIView.performWithoutAnimation {
                collection.performBatchUpdates {
                    applyData()
                    for (cell, id) in survivingCells {
                        if let row = self.rowByID[id],
                           changed.contains(id) || contextChanged {
                            self.configure(cell, row: row)
                        }
                    }
                    self.collection.deleteItems(at: deletes)
                    self.collection.insertItems(at: inserts)
                    self.layout.invalidateLayout(with: context)
                } completion: { [weak self] _ in
                    guard let self, self.batchID == operation, !self.detached else { return }
                    self.refreshVisibleCells()
                    self.layout.endBatch(operation)
                    self.batchID = nil
                    #if DEBUG
                    var evidence: [String: Any] = ["structural": true, "batchID": operation.uuidString]
                    if let mutationLanding {
                        evidence["mutationLandingRequestID"] = mutationLanding.requestID.uuidString
                        evidence["mutationLandingTargetID"] = mutationLanding.targetID.uuidString
                    }
                    self.recordEvent("inputDidUpdate", extra: evidence)
                    #endif
                    self.scheduleEmission()
                    if let pending = self.pendingInput { self.pendingInput = nil; self.update(pending) }
                }
            }
            #if DEBUG
            lastBatch = ["token": operation.uuidString, "anchorID": anchor?.uuidString ?? "", "oldOffsetY": oldOffset,
                         "coordinates": "layout-host-viewport", "stage": "batch-returned",
                         "tracking": collection.isTracking, "dragging": collection.isDragging, "decelerating": collection.isDecelerating]
            if let oldAnchorFrame { lastBatch?["oldAnchorY"] = oldAnchorFrame.minY - oldOffset }
            if let anchor, let frame = layout.frame(for: anchor) { lastBatch?["newAnchorY"] = frame.minY - collection.contentOffset.y }
            lastBatch?["layoutAdjustments"] = layout.batchAdjustments
            #endif
        } else {
            UIView.performWithoutAnimation {
                applyData()
                layout.invalidateLayout(with: context)
                // Metrics do not change a host's content key or publication.
                // Newly exposed/reused cells are still configured by UIKit's
                // data-source callback using the freshly installed rows.
                var refreshContent = !changed.isEmpty || contextChanged
                #if DEBUG
                refreshContent = refreshContent || ComposerLayoutWorkProbe.legacy
                #endif
                if refreshContent { refreshVisibleCells() }
            }
            #if DEBUG
            recordEvent("inputDidUpdate", extra: ["structural": false])
            #endif
        }
        // Viewport changes belong to the existing keyboard animator, outside
        // the atomic message-update block that disables content animations.
        // Use current input in case a batch completion admitted a newer update.
        if !defersKeyboardInset, collection.contentInset != input.configuration.viewportInsets {
            if input.configuration.readingTurnID != nil,
               input.configuration.viewportInsets.bottom < collection.contentInset.bottom {
                // On dismissal, publish the restored extent before shrinking
                // the inset. A dragged reading position stays legal as well.
                collection.layoutIfNeeded()
            }
            collection.contentInset = input.configuration.viewportInsets
        }
        if followsComposerHeight {
            // Apply the final editing height atomically with its footer.
            // Group controls can still supply their own interpolated geometry.
            UIView.performWithoutAnimation {
                collection.layoutIfNeeded()
                if let destination = layout.offset(for: .bottom) {
                    collection.setContentOffset(CGPoint(x: collection.contentOffset.x, y: destination), animated: false)
                }
            }
            let distance = collection.contentOffset.y - liftOrigin
            if next.composerTranscriptLift, abs(distance) > 0.5,
               !input.driver.externalViewportMotion, !collection.hasPendingAnimatedViewportResize,
               !nativeStreamMotionActive, pendingStreamDestination == nil {
                startEditLift(by: distance)
            }
        }
        scheduleEmission()
    }

    private func shouldDeferKeyboardInset() -> Bool {
        // UIKit can report both dragging and decelerating during a bounce.
        // Small rebounds can flow into the keyboard lift without returning to the old edge.
        guard userGesture, collection.isDecelerating, !touching, !collection.isTracking,
              collection.panGestureRecognizer.numberOfTouches == 0, !collection.selectionAutoscrolling,
              input.readsRepliesFromStart, input.allowsReadingEditFollow, !input.hasLater,
              input.streamingTailID == nil, input.disclosureOperation == nil,
              command == nil, pendingReadingPlacementID == nil, !input.driver.externalViewportMotion,
              input.configuration.viewportInsets.bottom - collection.contentInset.bottom > 80,
              input.configuration.viewportInsets.top == collection.contentInset.top,
              collection.contentInset.bottom <= collection.safeAreaInsets.bottom + 0.5,
              layout.readingRoom <= 0.5, layout.streamingBottomSlack == 0,
              let edge = layout.offset(for: .bottom), collection.contentOffset.y > edge + 32,
              let tail = rows.last(where: \.isMessage),
              layout.isMeasured(.init(id: tail.id, revision: tail.revision)),
              let editor = ComposerTextSelectionInteractionGate.focusedComposerInput,
              editor.window === collection.window else { return false }
        return AnyHashable(editor.identity.conversationID) == input.sessionID
    }

    private func refreshVisibleCells() {
        #if DEBUG
        ComposerLayoutWorkProbe.hit("cell.refreshPass")
        #endif
        for case let cell as NativeChatCell in collection.visibleCells {
            #if DEBUG
            ComposerLayoutWorkProbe.hit("cell.refreshVisit")
            #endif
            guard let index = collection.indexPath(for: cell)?.item, rows.indices.contains(index) else { continue }
            let row = rows[index]
            // A surviving cell may already have been configured inside the
            // batch. Reused/new cells still need their own key and publication.
            if cell.configuredKey != NativeChatRowKey(id: row.id, revision: row.revision) || cell.configuredPublication != input.publicationID {
                configure(cell, row: row)
            }
        }
    }
    private func configure(_ cell: NativeChatCell, row: NativeChatRow) {
        #if DEBUG
        ComposerLayoutWorkProbe.hit("cell.configure")
        #endif
        StreamLayoutWorkProbe.hit("cell.configure")
        cell.isViewportMotionActive = { [weak self] in
            guard let self, !self.detached, self.input.driver.controller === self else { return false }
            return self.input.driver.externalViewportMotion
                || self.editLift != nil
                || self.input.composerHeightPresentation?.isAnimating == true
                || self.collection.hasPendingAnimatedViewportResize
        }
        let key = NativeChatRowKey(id: row.id, revision: row.revision)
        let publication = input.publicationID
        if cell.configuredKey != key || cell.configuredPublication != publication {
            cell.textFramePublication = nil
            cell.refreshedTextPlacement = nil
            needsTextCoverageCheck = true
            // Keep a model-backed toggle's own revision, but never lend its
            // animation to a later stream update or unrelated publication.
            if cell.disclosureMotionID != input.disclosureOperation {
                cell.disclosureMotionID = nil
            }
        }
        cell.prepareHost(for: key)
        if cell.configuredKey != key {
            // A new answer can supersede a catch-up revision before the
            // hosted preference has reached the collection view.
            let detail = row.automaticDetail
            cell.firstCollapseFit = detail?.thinking == false && detail?.id == cell.openReasoningID
            cell.openReasoningID = detail?.thinking == true ? detail?.id : nil
            if cell.firstCollapseFit, streamMotionTailID == row.id {
                // The measurement may keep the same height for one frame.
                // Cancel its previous growth target before that frame runs.
                stopStreamMotion(reason: "reasoningCollapse", preserveVisible: true)
            }
        }
        cell.onRetireMeasurementHost = { [weak self] id, oldKey in
            self?.layout.retireMeasurementHost(id, key: oldKey)
        }
        if !cell.didResolveSendOffset, let origin = row.sendOrigin,
           let window = collection.window, origin.windowID == ObjectIdentifier(window),
           let frame = layout.frame(for: row.id) {
            cell.didResolveSendOffset = true
            let shown = collection.layer.presentation()?.bounds.origin.y ?? collection.contentOffset.y
            let top = collection.convert(CGPoint(x: 0, y: frame.minY), to: window).y
                + collection.contentOffset.y - shown
            let offset = origin.bubbleTop - top
            if input.configuration.readingTurnID != nil, offset.isFinite {
                // A row realized below the composer is already moving up with the
                // list. A negative local offset would pull it past its landing
                // and then animate it back down.
                cell.readingSendOffset = max(0, offset)
            } else if offset.isFinite, offset >= 0, offset <= 160 { cell.sendOffset = offset }
        }
        let measurementHostID = cell.measurementHostID
        cell.isDisclosureHostCurrent = { [weak self, weak cell] in
            guard let self, let cell, let currentRow = self.rowByID[row.id] else { return false }
            return !self.detached && self.input.driver.controller === self
                && cell.measurementHostID == measurementHostID
                && cell.configuredPublication == self.input.publicationID
                && cell.configuredKey == NativeChatRowKey(id: row.id, revision: currentRow.revision)
                && !self.collection.isDragging && !self.collection.isDecelerating
                && !self.input.driver.externalViewportMotion && self.command == nil
        }
        if cell.configuredKey != key { cell.messageLocalFrame = nil }
        cell.configuredKey = key; cell.configuredPublication = publication
        layout.bindMeasurementHost(cell, key: key)
        let sendOffset = cell.sendOffset
        let readingSendOffset = cell.readingSendOffset
        cell.contentConfiguration = UIHostingConfiguration {
            NativeChatHostedContent(lifetime: hostedContentLifetime, content: row.content)
                .environment(\.nativeChatTextHost, NativeChatTextHost(cell: cell, id: measurementHostID))
                .environment(\.nativeChatSendOffset, sendOffset)
                .environment(\.nativeChatReadingSendOffset, readingSendOffset)
                .environment(\.nativeChatRowDisclosureMotion, NativeChatRowDisclosureMotion(
                    begin: { [weak self, weak cell] in
                        guard let self, let cell, !self.detached,
                              self.input.driver.controller === self,
                              self.input.publicationID == publication,
                              cell.measurementHostID == measurementHostID,
                              cell.configuredKey == key,
                              cell.configuredPublication == self.input.publicationID else { return nil }
                        // A real disclosure tap chooses a reading position.
                        // Let this row grow from that position instead of
                        // having retained bottom-follow pull its header away.
                        // Send/keyboard/explicit commands keep their ownership;
                        // later commands already re-arm the existing driver.
                        if self.input.driver.positionIsBottomPinned,
                           !self.input.holdsAutomaticBottomFollow,
                           !self.input.driver.externalViewportMotion,
                           self.command == nil, !self.collection.isDragging,
                           !self.collection.isDecelerating {
                            self.input.driver.releasePosition(userOwned: true)
                        }
                        let operation = UUID()
                        cell.disclosureMotionID = operation
                        return operation
                    },
                    end: { [weak self, weak cell] operation in
                        guard let cell, cell.measurementHostID == measurementHostID,
                              cell.disclosureMotionID == operation else { return }
                        cell.disclosureMotionID = nil
                        if let self, self.needsTextCoverageCheck { self.scheduleEmission() }
                    }
                ))
                .frame(maxWidth: .infinity)
                .fixedSize(horizontal: false, vertical: true)
                // The hosting cell can move and resize while SwiftUI inserts
                // native text. Resolve one moving origin for the whole row.
                .geometryGroup()
                // A tail gaining footer space can outgrow the hosting view for
                // one layout pass. Accept its current height and keep the row
                // at the top until self-sizing catches up, instead of centering
                // the larger content above it. Intrinsic measurement stays ideal.
                .frame(minHeight: 0, maxHeight: .infinity, alignment: .top)
                .coordinateSpace(name: "native-chat-row")
                // The stored outer closure must also be weak; the inner capture
                // list alone would retain this cell and its controller through it.
                .backgroundPreferenceValue(NativeChatRowFramePreferenceKey.self) { [weak self, weak cell] frames in
                    // A context/revision can change while its CGRect stays equal.
                    // Observe the token too, so the new request gets a fresh
                    // child-layout observation without re-keying MessageRow.
                    Color.clear.onChange(of: NativeChatFrameObservation(key: key, publication: publication, frames: frames), initial: true) { [weak self, weak cell] _, observation in
                        guard let self, let cell, cell.configuredKey == observation.key,
                              cell.measurementHostID == measurementHostID,
                              self.input.publicationID == observation.publication,
                              self.rowByID[row.id]?.revision == observation.key.revision,
                              let frame = observation.frames[row.id],
                              frame.minX.isFinite, frame.minY.isFinite, frame.width.isFinite, frame.height.isFinite,
                              frame.width > 0, frame.height > 0 else { return }
                        cell.messageLocalFrame = frame
                        cell.textFramePublication = observation.publication
                        self.needsTextCoverageCheck = true
                        self.scheduleEmission()
                    }
                }
                .onPreferenceChange(NativeChatStableStreamingBottomKey.self) { [weak self, weak cell] source in
                    guard let self, let cell, !self.detached,
                          self.input.driver.controller === self,
                          cell.measurementHostID == measurementHostID,
                          cell.configuredKey == key,
                          cell.configuredPublication == self.input.publicationID else { return }
                    cell.firstCollapseFit = false
                    cell.stableStreamingBottomSource = source
                    if cell.needsPostCollapseFit, source != .reasoningCollapse {
                        cell.needsPostCollapseFit = false
                        cell.invalidateIntrinsicContentSize()
                    }
                }
                .onPreferenceChange(CodeDisclosureLayoutPreferenceKey.self) { [weak self, weak cell] frames in
                    guard let self, let cell, cell.measurementHostID == measurementHostID,
                          cell.configuredKey == key, self.input.publicationID == publication,
                          self.rowByID[row.id]?.revision == key.revision else { return }
                    self.pendingCodeFrames.merge(frames, uniquingKeysWith: { _, new in new })
                    self.scheduleEmission()
                }
                .id(row.id)
                .ignoresSafeArea()
        }.margins(.all, 0).minSize(width: 0, height: 0)
    }
    func collectionView(_ collectionView: UICollectionView, numberOfItemsInSection section: Int) -> Int { rows.count }
    func collectionView(_ collectionView: UICollectionView, cellForItemAt indexPath: IndexPath) -> UICollectionViewCell {
        let cell = collectionView.dequeueReusableCell(withReuseIdentifier: "native-chat", for: indexPath) as! NativeChatCell
        if rows.indices.contains(indexPath.item) { configure(cell, row: rows[indexPath.item]) }
        return cell
    }
    func collectionView(_ collectionView: UICollectionView, willDisplay cell: UICollectionViewCell, forItemAt indexPath: IndexPath) {
        guard let cell = cell as? NativeChatCell, rows.indices.contains(indexPath.item) else { return }
        let row = rows[indexPath.item]
        if let lift = editLift { attachEditLift(lift, to: cell.layer) }
        if cell.configuredKey != NativeChatRowKey(id: row.id, revision: row.revision) || cell.configuredPublication != input.publicationID { configure(cell, row: row) }
        needsTextCoverageCheck = true
        scheduleEmission()
    }
    func collectionView(_ collectionView: UICollectionView, didEndDisplaying cell: UICollectionViewCell, forItemAt indexPath: IndexPath) {
        if editLift != nil { cell.layer.removeAnimation(forKey: Self.liftKey) }
        (cell as? NativeChatCell)?.disclosureMotionID = nil
    }

    private func phaseNow() -> NativeChatScrollPhase {
        if collection.selectionAutoscrolling { return .interacting }
        if (touching || collection.isTracking) && collection.isDragging { return .interacting }
        if touching || collection.isTracking { return .tracking }
        if collection.isDecelerating { return .decelerating }
        if sendScrollLink != nil || animator != nil || nativeAnimatedCommandID != nil || input.driver.externalViewportMotion { return .animating }
        return .idle
    }
    fileprivate func refreshPhase() { scheduleEmission() }

    // geometry() omits visible rows while a new text revision is being sized.
    // Only the row origin can establish that a missing message is below the viewport.
    fileprivate func isMessageBelowViewport(_ id: UUID) -> Bool {
        guard isViewLoaded, !detached, attachmentReady,
              input.driver.controller === self, rowByID[id]?.isMessage == true,
              let frame = layout.frame(for: id), frame.minY.isFinite else { return false }
        return frame.minY >= collection.bounds.maxY
    }

    private func geometry() -> NativeChatScrollGeometry {
        var frames: [UUID: CGRect] = [:]
        for case let cell as NativeChatCell in collection.visibleCells {
            guard let key = cell.configuredKey, let row = rowByID[key.id], row.isMessage,
                  row.revision == key.revision, layout.isMeasured(key),
                  let local = cell.messageLocalFrame, let expected = layout.frame(for: key.id),
                  abs(cell.frame.minY - expected.minY) <= 0.5,
                  abs(cell.frame.width - expected.width) <= 0.01,
                  abs(cell.frame.height - expected.height) <= 0.5 else { continue }
            let document = cell.contentView.convert(local, to: collection)
            frames[key.id] = document.offsetBy(dx: -collection.contentOffset.x, dy: -collection.contentOffset.y)
        }
        return .init(publicationID: input.publicationID, sessionID: input.sessionID, frames: frames,
                     bottomSpacerFrame: layout.spacerFrame.offsetBy(dx: -collection.contentOffset.x, dy: -collection.contentOffset.y),
                     messageBottomClearance: layout.configuration.bottom,
                     readingTurnID: layout.configuration.readingTurnID,
                     contentSize: layout.reportedContentSize, minimumContentHeight: layout.minimumHeight,
                     contentInsets: collection.adjustedContentInset,
                     contentOffset: collection.contentOffset, containerSize: collection.bounds.size, visibleRect: collection.bounds)
    }
    /// Offset KVO can precede UIKit moving the cells. Check coverage only after
    /// current host geometry agrees with the accepted layout, including a fresh
    /// SwiftUI frame acknowledgement for this publication. Failed checks wait
    /// for an existing layout/frame/batch event; they never enqueue a retry.
    private func refreshPendingTextCoverage() {
        guard needsTextCoverageCheck, !refreshingTextCoverage,
              !detached, attachmentReady, input.driver.controller === self,
              collection.window != nil, batchID == nil,
              !input.driver.externalViewportMotion, command == nil,
              animator == nil, nativeAnimatedCommandID == nil else { return }
        needsTextCoverageCheck = false
        refreshingTextCoverage = true
        defer { refreshingTextCoverage = false }
        for case let cell as NativeChatCell in collection.visibleCells {
            guard let index = collection.indexPath(for: cell)?.item,
                  rows.indices.contains(index), rows[index].isMessage else { continue }
            let row = rows[index]
            let key = NativeChatRowKey(id: row.id, revision: row.revision)
            guard cell.window === collection.window, !cell.isHidden, cell.alpha > 0,
                  cell.disclosureMotionID == nil,
                  cell.configuredKey == key,
                  cell.configuredPublication == input.publicationID,
                  cell.textFramePublication == input.publicationID,
                  layout.isMeasured(key, by: cell.measurementHostID), let local = cell.messageLocalFrame,
                  let expected = layout.frame(for: key.id),
                  abs(cell.frame.minX - expected.minX) <= 0.01,
                  abs(cell.frame.minY - expected.minY) <= 0.5,
                  abs(cell.frame.width - expected.width) <= 0.01,
                  abs(cell.frame.height - expected.height) <= 0.5 else {
                needsTextCoverageCheck = true
                continue
            }
            // Collection content coordinates deliberately exclude scroll offset:
            // ordinary scrolling is already covered by the text's KVO path.
            let placement = NativeChatTextPlacement(
                key: key, publication: input.publicationID, hostID: cell.measurementHostID,
                cellFrame: cell.convert(cell.bounds, to: collection),
                messageFrame: cell.contentView.convert(local, to: collection))
            guard cell.refreshedTextPlacement != placement else { continue }
            // Consume before calling into UIKit so a reentrant event cannot
            // repeat this placement or have its new pending work erased.
            cell.refreshedTextPlacement = placement
            StreamLayoutWorkProbe.hit("text.coveragePlacementRefresh")
            MessageTextViewportDrawing.refreshAfterLayout(in: cell.contentView, visibleOnly: true)
        }
    }

    #if DEBUG
    fileprivate func landingProbe() -> [String: Any] {
        var cells: [[String: Any]] = []
        for case let cell as NativeChatCell in collection.visibleCells {
            guard let key = cell.configuredKey else { continue }
            let expected = layout.frame(for: key.id)
            cells.append(["id": key.id.uuidString,
                "revisionMatches": rowByID[key.id]?.revision == key.revision,
                "measured": layout.isMeasured(key),
                "local": String(describing: cell.messageLocalFrame),
                "cell": String(describing: cell.frame),
                "expected": String(describing: expected)])
        }
        return ["controller": true, "detached": detached, "attached": attachmentReady,
            "command": command != nil, "touching": touching, "userGesture": userGesture,
            "nativeMotion": nativeStreamMotionActive,
            "pendingDestination": pendingStreamDestination ?? -999,
            "cells": cells, "tail": rows.last(where: \.isMessage)?.id.uuidString ?? ""]
    }
    #endif
    fileprivate func currentGeometrySnapshot() -> NativeChatScrollGeometry? {
        guard isViewLoaded, !detached, attachmentReady,
              input.driver.controller === self else { return nil }
        return geometry()
    }
    private func scheduleEmission() {
        StreamLayoutWorkProbe.hit("geometry.schedule")
        guard !detached, !emissionScheduled else { StreamLayoutWorkProbe.hit("geometry.coalesced"); return }
        emissionScheduled = true
        Task { @MainActor [weak self] in
            await Task.yield()
            guard let self else { return }
            self.emissionScheduled = false
            guard !self.detached, self.attachmentReady, self.isViewLoaded,
                  self.input.driver.controller === self else { return }
            // Use the latest configuration. A dismissal or a new drag may
            // replace the opening before the original bounce has ended.
            if self.defersKeyboardInset, !self.collection.isDecelerating || self.collection.isTracking {
                self.defersKeyboardInset = false
                self.collection.contentInset = self.input.configuration.viewportInsets
                // Publish this resize before idle can rearm a nonanimated edge.
                self.collection.setNeedsLayout()
                self.collection.layoutIfNeeded()
            }
            if self.pendingReadingPlacementID != nil { self.placeReadingTurnIfReady() }
            if self.layout.holdingCompletionEdge, !self.collection.isDragging, !self.collection.isDecelerating {
                self.layout.endStretchedDrag()
                self.collection.layoutIfNeeded()
            }
            self.releaseStreamSlackIfPossible()
            self.finishStreamFollowIfNeeded()
            let sampledCommandID = self.command?.id
            let geometry = self.geometry()
            StreamLayoutWorkProbe.hit("geometry.computed")
            if self.input.driver.latestGeometry != geometry {
                StreamLayoutWorkProbe.hit("geometry.published")
                self.input.driver.publish(geometry)
                self.input.onGeometry(geometry)
            }
            let nextPhase = self.phaseNow(), oldPhase = self.input.driver.phase
            if nextPhase != oldPhase {
                self.input.driver.publishPhase(nextPhase, geometry: geometry)
                self.input.onPhase(.init(oldPhase: oldPhase, newPhase: nextPhase, geometry: geometry))
            }
            if !self.pendingCodeFrames.isEmpty {
                let frames = self.pendingCodeFrames; self.pendingCodeFrames = [:]
                self.input.driver.codeLayoutEvents.send(frames); self.input.onCodeLayout(frames)
            }
            // During a bounce the final row can grow before UIKit settles.
            // Remember the measured edge now, but only hand it off at idle.
            let released = nextPhase == .decelerating && oldPhase != nextPhase && self.userGesture
            if released || (nextPhase == .idle && (self.userGesture || oldPhase == .decelerating)),
               let id = self.input.readingSendPlacementID, self.input.readingGestureTurnID == id,
               !self.input.hasLater, self.command == nil, self.pendingReadingPlacementID == nil,
               released || !self.collection.isDragging, self.collection.panGestureRecognizer.numberOfTouches == 0,
               self.layout.readingContentReachesBottom, let edge = self.layout.offset(for: .bottom),
               self.collection.contentOffset.y >= edge - 1, released || self.collection.contentOffset.y <= edge + 1,
               let tail = self.rows.last(where: \.isMessage),
               self.input.streamingTailID == nil || self.input.streamingTailID == tail.id,
               self.readingEndReached == nil || self.readingEndReached?.tailID == tail.id,
               self.layout.isMeasured(.init(id: tail.id, revision: tail.revision)) {
                if !released { self.userGesture = false }
                if self.readingEndReached == nil, self.input.streamingTailID != nil {
                    self.readingEndReached = .init(turnID: id, tailID: tail.id, requiresKeyboard: false, arrivalOffset: edge)
                }
            }
            if let end = self.readingEndReached, nextPhase == .idle,
               !self.touching, !self.userGesture, !self.collection.isTracking {
                self.readingEndReached = nil
                if self.input.readingGestureTurnID == end.turnID,
                   end.arrivalOffset.map({ offset in
                       self.collection.contentOffset.y >= offset - 1 && self.input.readingSendPlacementID == end.turnID
                           && self.rows.last(where: \.isMessage)?.id == end.tailID
                   }) ?? true,
                   !end.requiresKeyboard || (end.keyboardOpened && self.layout.readingContentReachesBottom) {
                    self.input.onReadingTurnReachedEnd(end)
                }
            }
            self.completeCommandIfReady(geometry, sampledCommandID: sampledCommandID)
            self.refreshPendingTextCoverage()
            #if DEBUG
            if FullMotionCostProbe.enabled, self.input.streamingTailID == nil,
               let last = self.rows.last, let tail = self.rows.last(where: \.isMessage) {
                FullMotionCostProbe.finishIfReady(
                    self.layout.isMeasured(.init(id: last.id, revision: last.revision))
                        && geometry.frames[tail.id] != nil,
                    height: geometry.contentSize.height,
                    gap: geometry.contentSize.height - geometry.containerSize.height
                        + geometry.contentInsets.bottom - geometry.contentOffset.y)
            }
            #endif
            #if DEBUG
            self.updateAccessibility(geometry)
            #endif
        }
    }

    func scrollViewShouldScrollToTop(_ scrollView: UIScrollView) -> Bool {
        // Keep the controller as UIKit's weak delegate for its whole lifetime.
        // The registration validates ownership before requesting the existing
        // historical-top navigation; UIKit must not also jump its local window.
        guard scrollView === collection, !detached,
              input.driver.controller === self else { return false }
        input.onStatusBarScrollToTop(scrollView)
        return false
    }

    private func canFollowComposerEdit(_ next: NativeChatTranscript, isReadingEdit: Bool) -> Bool {
        if !next.holdsAutomaticBottomFollow {
            return input.driver.positionIsBottomPinned && !input.driver.positionIsUserOwned
        }
        // Editing at the visible end may move that edge without opting the
        // reader into streamed updates. Measure it before installing the new footer.
        guard isReadingEdit,
              !next.hasLater, pendingReadingPlacementID == nil, next.disclosureOperation == nil,
              !input.driver.externalViewportMotion, !collection.hasPendingAnimatedViewportResize,
              let end = layout.offset(for: .bottom) else { return false }
        let offset = collection.contentOffset.y
        let distance = end - offset
        // An attachment may be the first thing to cover the completed reply.
        // The one-line reading guide excludes ordinary draft line changes.
        return abs(distance) <= 1
            || (next.configuration.readingComposerHeight > input.configuration.readingComposerHeight + 0.5
                && isAtEdgeBeforeCompletion(offset: offset, distance: distance))
    }

    private func isAtEdgeBeforeCompletion(
        offset: CGFloat, distance: CGFloat, openingIn viewport: CGSize? = nil
    ) -> Bool {
        guard let edge = readingEdgeBeforeCompletion,
              edge.keyboardViewport == nil || edge.keyboardViewport == viewport else { return false }
        return abs(offset - edge.offset) <= 1 && distance > 0 && distance <= 56
    }

    fileprivate func readingTurnOffset(for id: UUID) -> CGFloat? {
        guard layout.configuration.readingTurnID == id, let row = layout.frame(for: id) else { return nil }
        return layout.readingOffset(for: row)
    }

    /// A short reply can rest above the composer using temporary reading room.
    /// Removing it here would make UIKit clamp the offset before navigation.
    /// Pin the actual tail to its final viewport position while the room exists.
    fileprivate func readingReturnTarget(for turnID: UUID) -> NativeChatScrollTarget? {
        guard input.configuration.readingTurnID == turnID, !input.hasLater, !UIAccessibility.isReduceMotionEnabled,
              let tail = rows.last(where: \.isMessage),
              let frame = layout.frame(for: tail.id),
              let paddedEnd = layout.offset(for: .bottom) else { return nil }
        let room = layout.readingRoom
        let destination = max(-collection.adjustedContentInset.top, paddedEnd - room)
        guard room > 0.5, collection.contentOffset.y > destination + 1 else { return nil }
        return .rowBottom(tail.id, frame.maxY - destination)
    }

    private func readingKeyboardOffset(from previous: NativeChatViewportMetrics,
                                       to current: NativeChatViewportMetrics,
                                       editedHeight: Bool) -> CGFloat? {
        // A real edit can arrive after the keyboard looks settled, while it
        // still owns the viewport. Continue that motion only at its old edge.
        let editsUnderKeyboard = editedHeight && input.driver.externalViewportMotion
            && input.allowsReadingEditFollow && input.streamingTailID == nil
            && input.disclosureOperation == nil && batchID == nil && !input.driver.initialBottomPositionPending
            && !touching && !collection.isTracking
            && !collection.isDragging && !collection.isDecelerating
            && previous.size == current.size && previous.insets == current.insets
        // Switching keyboards can move the lower inset by much less than a
        // full opening. Follow only a settled reader at the measured edge below.
        let switchingKeyboards = previous.size == current.size && previous.insets.top == current.insets.top
            && min(previous.insets.bottom, current.insets.bottom) > 80
            && abs(current.insets.bottom - previous.insets.bottom) > 0.5
            && input.allowsReadingEditFollow && input.streamingTailID == nil
            && !touching && !collection.isTracking
        guard let id = input.readingSendPlacementID, !input.hasLater,
              pendingReadingPlacementID == nil, command == nil, !userGesture,
              previous.size.width == current.size.width,
              editsUnderKeyboard || switchingKeyboards || abs(current.viewportHeight - previous.viewportHeight) > 80,
              abs(current.insets.bottom - layout.configuration.viewportInsets.bottom) <= 0.5,
              let questionOffset = readingTurnOffset(for: id) else { return nil }
        // Read the measured end of the rows, excluding temporary reading room.
        // In a short turn, some or all of the keyboard can fit in that room.
        let end = layout.spacerFrame.minY
        func edge(in metrics: NativeChatViewportMetrics) -> CGFloat {
            max(-metrics.insets.top, questionOffset,
                end + metrics.composerBottomClearance + metrics.insets.bottom - metrics.size.height)
        }
        // A reader further up in the transcript keeps their chosen position.
        let tolerance: CGFloat = editsUnderKeyboard ? 1 : 2
        let distance = edge(in: previous) - previous.offset.y
        if abs(distance) > tolerance {
            // Require the same resting offset as well as a nearby final edge.
            let opening = current.size == previous.size && current.insets.top == previous.insets.top
                && current.insets.bottom - previous.insets.bottom > 80
            guard !editedHeight, current.viewportHeight < previous.viewportHeight, !touching,
                  isAtEdgeBeforeCompletion(offset: previous.offset.y, distance: distance,
                                           openingIn: opening ? previous.size : nil) else { return nil }
        }
        return min(current.bottomOffsetY, edge(in: current))
    }

    /// The next geometry sample may precede the layout callback that starts
    /// the keyboard lift. Use its actual destination without starting a scroll.
    fileprivate func isPositioningReadingTurn(_ id: UUID) -> Bool {
        guard input.readingSendPlacementID == id else { return false }
        if pendingReadingPlacementID == id { return true }
        if sendScrollLink != nil, case .readingTurn(id)? = command?.target { return true }
        guard !touching, !collection.isTracking, !collection.isDragging, !collection.isDecelerating,
              let previous = collection.lastLayoutMetrics else { return false }
        let current = collection.metrics
        guard current.insets.bottom > previous.insets.bottom,
              let target = readingKeyboardOffset(from: previous, to: current, editedHeight: false)
        else { return false }
        return abs(target - current.bottomOffsetY) <= 2
    }

    private func placeReadingTurnIfReady() {
        guard let id = pendingReadingPlacementID, input.configuration.readingTurnID == id,
              collection.window != nil, collection.bounds.height > 0, batchID == nil,
              !input.driver.externalViewportMotion, !userGesture, !collection.isTracking,
              !collection.isDragging, !collection.isDecelerating, layout.frame(for: id) != nil else { return }
        pendingReadingPlacementID = nil
        input.driver.animateReadingTurn(to: .readingTurn(id), duration: 0.38, timing: .send)
    }

    private func observeReadingGesture(_ scroll: UIScrollView, delta: CGFloat, id: UUID) {
        guard userGesture, !input.hasLater, !layout.applyingChange, batchID == nil else { return }
        let pan = scroll.panGestureRecognizer
        if scroll.isTracking && (pan.state == .began || pan.state == .changed) {
            let panY = pan.translation(in: scroll).y
            let travel = lastReadingPanY - panY
            guard abs(travel) >= 1 else { return }
            lastReadingPanY = panY
            readingPanTowardLatest = travel > 0
            if !readingPanTowardLatest {
                // A reversal inside the rubber band can still yield to a keyboard
                // opening during the bounce. Leaving the edge cancels it entirely.
                if readingEndReached?.keyboardOpened == false, input.streamingTailID == nil,
                   let bottom = layout.offset(for: .bottom), scroll.contentOffset.y > bottom + 0.5 {
                    readingEndReached?.requiresKeyboard = true
                } else {
                    readingEndReached = nil
                }
                return
            }
        } else if !scroll.isDecelerating || delta <= 0 {
            return
        }
        recordReadingEndIfReached(scroll, id: id)
    }

    private func recordReadingEndIfReached(_ scroll: UIScrollView, id: UUID) {
        guard readingPanTowardLatest, !input.hasLater,
              let bottom = layout.offset(for: .bottom), bottom - scroll.contentOffset.y <= 4,
              let tail = rows.last(where: \.isMessage),
              layout.isMeasured(.init(id: tail.id, revision: tail.revision)) else { return }
        // A short reply may still have room below it. Remember this
        // edge for a keyboard opening only. A real content edge takes precedence.
        let requiresKeyboard = !layout.readingContentReachesBottom
        if readingEndReached?.turnID != id || (readingEndReached?.requiresKeyboard == true && !requiresKeyboard) {
            readingEndReached = NativeChatReadingEnd(turnID: id, tailID: tail.id, requiresKeyboard: requiresKeyboard)
        }
    }

    func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
        guard input.driver.controller === self else { return }
        // Release an external keyboard motion before UIScrollView establishes
        // the drag's offset. Deferred phase publication can otherwise replace
        // the first finger movement with an older presentation position.
        input.driver.userDragWillBeginEvents.send(scrollView)
        cancelHostedDisclosureMotions()
        input.driver.releasePosition(userOwned: true)
        pendingReadingPlacementID = nil
        readingEndReached = nil
        readingEdgeBeforeCompletion = nil
        readingPanTowardLatest = false
        readingDragStartY = scrollView.contentOffset.y
        lastReadingPanY = scrollView.panGestureRecognizer.translation(in: scrollView).y
        userGesture = true; previousOffset = scrollView.contentOffset.y
        refreshPhase()
    }

    private func cancelHostedDisclosureMotions() {
        for case let cell as NativeChatCell in collection.visibleCells {
            cell.disclosureMotionID = nil
        }
    }
    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        let delta = scrollView.contentOffset.y - previousOffset
        previousOffset = scrollView.contentOffset.y
        if layout.holdingCompletionEdge, scrollView.isTracking, scrollView.isDragging,
           !layout.applyingChange, abs(delta) > 0.01 {
            // A further drag owns the new range, even before the finger lifts.
            _ = layout.rebaseReadingDrag()
            layout.endStretchedDrag()
        }
        if let id = input.readingGestureTurnID { observeReadingGesture(scrollView, delta: delta, id: id) }
        scheduleEmission()
        guard input.driver.controller === self, visible, userGesture, !layout.applyingChange, batchID == nil,
              scheduledPage == nil, requestedPagePublication != input.publicationID else { return }
        let direction: CGFloat
        if scrollView.isTracking && (scrollView.panGestureRecognizer.state == .began || scrollView.panGestureRecognizer.state == .changed) {
            direction = -scrollView.panGestureRecognizer.velocity(in: scrollView).y
        } else if scrollView.isDecelerating { direction = delta } else { return }
        let threshold = max(300, scrollView.bounds.height)
        let earlier = direction < 0 && input.hasEarlier && scrollView.contentOffset.y + scrollView.adjustedContentInset.top < threshold
        let later = direction > 0 && input.hasLater && scrollView.contentSize.height + scrollView.adjustedContentInset.bottom - scrollView.bounds.maxY < threshold
        guard earlier || later else { return }
        let publication = input.publicationID
        scheduledPage = Task { @MainActor [weak self] in
            await Task.yield()
            guard let self, !Task.isCancelled else { return }
            self.scheduledPage = nil
            guard self.input.driver.controller === self, self.visible, self.userGesture,
                  self.batchID == nil, self.input.publicationID == publication else { return }
            self.requestedPagePublication = publication
            let loaded = earlier ? self.input.onPageEarlier() : self.input.onPageLater()
            if !loaded { self.requestedPagePublication = nil }
        }
    }
    func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
        if !decelerate || !layout.holdingCompletionEdge { layout.endStretchedDrag() }
        if !decelerate {
            if let id = input.readingGestureTurnID { recordReadingEndIfReached(scrollView, id: id) }
            userGesture = false
        }
        refreshPhase()
    }
    func scrollViewDidEndScrollingAnimation(_ scrollView: UIScrollView) {
        if scrollView === collection, nativeStreamMotionActive {
            nativeStreamMotionActive = false
            #if DEBUG
            FullMotionProbe.shared.nativeViewportMotion = false
            FullMotionProbe.event("native-finish", scroll: collection)
            #endif
            releaseStreamSlackIfPossible()
        }
        guard scrollView === collection, let id = nativeAnimatedCommandID,
              command?.id == id, input.driver.controller === self else { return }
        nativeAnimatedCommandID = nil
        command?.animationFinished = true
        scheduleEmission()
        refreshPhase()
    }
    func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
        if let id = input.readingGestureTurnID { recordReadingEndIfReached(scrollView, id: id) }
        userGesture = false
        refreshPhase()
    }
    func scrollViewDidChangeAdjustedContentInset(_ scrollView: UIScrollView) { scheduleEmission() }

    // Research route: UIKit animates the actual viewport after tail measurement.
    // Measurement and scrolling share one owner. Commit enough of a height
    // change in that same layout pass to keep the tail above the composer;
    // UIKit can animate only the remaining visible clearance.
    private var streamMotionTailID: UUID?
    private var pendingStreamDestination: CGFloat?
    private var nativeStreamMotionActive = false
    private var streamFollowDestination: CGFloat?
    private var streamFollowFinishing = false

    private func admitsNativeStreamMotion(tail: UUID) -> Bool {
        guard NativeStreamMotionConfiguration.enabled, !UIAccessibility.isReduceMotionEnabled,
              input.driver.controller === self, !detached, attachmentReady,
              input.streamingTailID == tail
                || ((nativeStreamMotionActive || streamFollowDestination != nil || layout.streamingBottomSlack > 0)
                    && streamMotionTailID == tail),
              rows.last(where: \.isMessage)?.id == tail,
              input.driver.positionIsBottomPinned, !input.holdsAutomaticBottomFollow,
              !input.hasLater, input.mutationLanding == nil, input.disclosureOperation == nil,
              !input.driver.externalViewportMotion, command == nil, batchID == nil,
              input.driver.bottomLandingValidationID == nil,
              !touching, !userGesture, !collection.isTracking,
              !collection.isDragging, !collection.isDecelerating else { return false }
        return !(collection.layer.animationKeys() ?? []).contains { key in
            guard let motion = collection.layer.animation(forKey: key) as? CAPropertyAnimation else { return false }
            return ["bounds", "bounds.origin", "bounds.origin.y"].contains(motion.keyPath ?? "")
        }
    }

    fileprivate var ownsStreamingViewportMotion: Bool {
        // During collapse the row itself reconciles the bottom. A separate
        // geometry correction would jump to the superseded growth target.
        guard let tail = streamMotionTailID,
              nativeStreamMotionActive || pendingStreamDestination != nil
                || layout.isClosingReasoning(tail) else { return false }
        return admitsNativeStreamMotion(tail: tail)
    }

    private var sendScrollLink: CADisplayLink?
    private var sendScrollTrajectory: NativeChatSendTrajectory?

    private func stopSendScroll() {
        sendScrollLink?.invalidate()
        sendScrollLink = nil
        sendScrollTrajectory = nil
    }

    @objc private func advanceSendScroll(_ link: CADisplayLink) {
        guard let command, input.driver.controller === self,
              input.driver.positionCommandID == command.id,
              !detached, attachmentReady, collection.window != nil,
              !input.driver.externalViewportMotion,
              let destination = layout.offset(for: command.target),
              var trajectory = sendScrollTrajectory else {
            stopSendScroll()
            cancelCommand(reason: "sendOwnerChanged")
            return
        }
        let sample = trajectory.advance(to: destination, from: collection.contentOffset.y,
                                        at: CACurrentMediaTime())
        sendScrollTrajectory = trajectory
        collection.setContentOffset(CGPoint(x: collection.contentOffset.x,
            y: sample.position), animated: false)
        guard self.command?.id == command.id, sendScrollLink === link else { return }
        if sample.finished {
            collection.layoutIfNeeded()
            guard self.command?.id == command.id, sendScrollLink === link,
                  let bottom = layout.offset(for: command.target),
                  abs(bottom - collection.contentOffset.y) <= 1 else { return }
            stopSendScroll()
            self.command?.animationFinished = true
            scheduleEmission()
            refreshPhase()
        }
    }

    private func prepareStreamMeasurement(tail: UUID, destination: CGFloat, stableBottom: Bool) -> (offset: CGFloat, slack: CGFloat)? {
        // The active timeline reads the new bottom on its next frame. Applying
        // another bottom adjustment here would move the viewport twice.
        if sendScrollLink != nil { return (0, layout.streamingBottomSlack) }
        #if DEBUG
        if input.driver.bottomLandingValidationID != nil, command == nil,
           input.streamingTailID == tail, input.driver.positionIsBottomPinned {
            FullMotionProbe.event("navigation-handoff-growth", scroll: collection,
                extra: ["destination": destination, "tail": tail.uuidString])
        }
        #endif
        guard destination.isFinite, admitsNativeStreamMotion(tail: tail) else { return nil }
        let baseDestination = destination - layout.streamingBottomSlack
        if stableBottom {
            stopStreamMotion(reason: "structured-growth", preserveVisible: false)
            return (baseDestination - collection.contentOffset.y, 0)
        }
        if streamMotionTailID != tail { streamFollowDestination = nil }
        streamMotionTailID = tail
        streamFollowFinishing = false
        let clearance = max(0, input.configuration.bottomFollowClearance)
        let current = collection.contentOffset.y
        // Keep the original distance above the composer. Only a contraction
        // borrows a bounded, temporary footer: the viewport can stay put while
        // the shorter text moves away from the composer. Later growth consumes
        // that slack before continuing the unchanged native easing.
        let capacity = input.streamingTailID == tail
            ? min(32, max(0, input.composerHeightPresentation?.additionalMessageClearance ?? 0))
            : 0
        let contraction = (streamFollowDestination ?? current) - baseDestination
        let slack = contraction > 0 && contraction <= capacity ? contraction : 0
        let target = baseDestination + slack
        streamFollowDestination = input.streamingTailID == tail ? target : nil
        pendingStreamDestination = target
        // A resumed thought may add several lines. Let the existing UIKit
        // motion cover that distance instead of jumping to the last line.
        let visibleStart = rowByID[tail]?.catchingUpReasoning == true
            ? min(target, current) : min(target, max(current, target - clearance))
        return (visibleStart - current, slack)
    }

    private func releaseStreamSlackIfPossible() {
        guard input.streamingTailID == nil, layout.streamingBottomSlack > 0,
              let bottom = layout.offset(for: .bottom),
              collection.contentOffset.y <= bottom - layout.streamingBottomSlack + 0.5 else { return }
        // The viewport already fits the real content. This footer-only layout
        // change neither resizes a message nor adjusts the visible offset.
        let context = NativeChatInvalidation()
        context.streamingBottomSlack = 0
        layout.invalidateLayout(with: context)
        streamFollowFinishing = false
    }

    private func finishStreamFollowIfNeeded() {
        guard input.streamingTailID == nil, !streamFollowFinishing,
              streamFollowDestination != nil || layout.streamingBottomSlack > 0,
              let tail = streamMotionTailID,
              let row = rows.last(where: \.isMessage), row.id == tail,
              layout.isMeasured(.init(id: row.id, revision: row.revision)),
              admitsNativeStreamMotion(tail: tail),
              let bottom = layout.offset(for: .bottom) else { return }
        streamFollowDestination = nil
        pendingStreamDestination = nil
        streamFollowFinishing = true
        startNativeStreamMotion(to: bottom - layout.streamingBottomSlack, tail: tail)
        releaseStreamSlackIfPossible()
    }

    private func flushPendingStreamMotion() {
        guard let destination = pendingStreamDestination else { return }
        pendingStreamDestination = nil
        guard let tail = streamMotionTailID, admitsNativeStreamMotion(tail: tail) else { return }
        startNativeStreamMotion(to: destination, tail: tail)
    }

    private func updateStreamMotion(previous: NativeChatViewportMetrics,
                                    current: NativeChatViewportMetrics) {
        guard previous.size == current.size, previous.insets == current.insets,
              !input.driver.externalViewportMotion else {
            stopStreamMotion(reason: "viewport", preserveVisible: false)
            return
        }
        flushPendingStreamMotion()
    }

    private func startNativeStreamMotion(to destination: CGFloat, tail: UUID) {
        let from = collection.contentOffset.y
        guard abs(destination - from) > 0.5 else {
            stopStreamMotion(reason: "measuredAtBottom", preserveVisible: false, preserveFollowTarget: true)
            return
        }
        // Retargeting can synchronously finish the old UIKit scroll. Publish
        // the replacement owner after that callback, not before it can clear it.
        collection.setContentOffset(CGPoint(x: collection.contentOffset.x, y: destination), animated: true)
        nativeStreamMotionActive = true
        #if DEBUG
        FullMotionProbe.shared.nativeViewportMotion = true
        FullMotionProbe.event("start", scroll: collection, extra: [
            "from": from, "to": destination, "tail": tail.uuidString,
            "streaming": input.streamingTailID != nil, "route": "native-viewport",
            "external": input.driver.externalViewportMotion, "command": command != nil,
            "holdSend": input.holdsAutomaticBottomFollow])
        #endif
    }

    private func stopStreamMotion(reason: String, preserveVisible: Bool, preserveFollowTarget: Bool = false) {
        if !preserveFollowTarget { streamFollowDestination = nil; streamFollowFinishing = false }
        pendingStreamDestination = nil
        guard nativeStreamMotionActive else { return }
        nativeStreamMotionActive = false
        #if DEBUG
        FullMotionProbe.shared.nativeViewportMotion = false
        #endif
        let before = collection.contentOffset.y
        collection.setContentOffset(collection.contentOffset, animated: false)
        #if DEBUG
        FullMotionProbe.event("stop", scroll: collection, extra: [
            "reason": reason, "before": before, "after": collection.contentOffset.y,
            "external": input.driver.externalViewportMotion,
            "pinned": input.driver.positionIsBottomPinned])
        #endif
    }

    private var displayedLift: CGFloat {
        guard let lift = editLift else { return 0 }
        // The cubic has linear time and quadratic ease-out. This also gives
        // the exact remaining translation before a presentation layer exists.
        let left = max(0, min(1, 1 - (CACurrentMediaTime() - lift.begin) / EditLift.duration))
        return lift.distance * left * left
    }

    private func startEditLift(by delta: CGFloat) {
        let preferredRate = min(80, Float(collection.window?.screen.maximumFramesPerSecond ?? 60))
        let frameRateRange: CAFrameRateRange? = preferredRate > 60
            ? CAFrameRateRange(minimum: preferredRate, maximum: preferredRate, preferred: preferredRate)
            : nil
        let lift = EditLift(distance: displayedLift + delta, frameRateRange: frameRateRange)
        editLift = lift
        let bounds = collection.bounds
        layout.composerMotionCoverage = bounds.union(bounds.offsetBy(dx: 0, dy: -lift.distance))
        collection.setNeedsLayout()
        CATransaction.begin()
        CATransaction.setCompletionBlock { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.editLift?.id == lift.id else { return }
                self.editLift = nil
                self.layout.composerMotionCoverage = nil
                self.collection.setNeedsLayout()
            }
        }
        for cell in collection.visibleCells { attachEditLift(lift, to: cell.layer) }
        CATransaction.commit()
    }

    private func attachEditLift(_ lift: EditLift, to layer: CALayer) {
        guard CACurrentMediaTime() < lift.begin + EditLift.duration else { return }
        let animation = CABasicAnimation(keyPath: "transform.translation.y")
        animation.isAdditive = true
        animation.fromValue = lift.distance
        animation.toValue = 0
        animation.beginTime = layer.convertTime(lift.begin, from: nil)
        animation.duration = EditLift.duration
        animation.timingFunction = CAMediaTimingFunction(controlPoints: 1.0/3, 2.0/3, 2.0/3, 1)
        if let range = lift.frameRateRange { animation.preferredFrameRateRange = range }
        layer.add(animation, forKey: Self.liftKey)
    }

    fileprivate func cancelComposerTranscriptLift() {
        guard editLift != nil else { return }
        let remaining = displayedLift
        editLift = nil
        layout.composerMotionCoverage = nil
        for cell in collection.visibleCells { cell.layer.removeAnimation(forKey: Self.liftKey) }
        if !detached, input.driver.controller === self {
            UIView.performWithoutAnimation {
                collection.contentOffset.y -= remaining
                collection.layoutIfNeeded()
            }
        }
    }

    fileprivate func cancelCommand(requestID: UUID? = nil, reason: String = "superseded") {
        // An explicit owner release also cancels the uncommanded mutation
        // handoff. A late cancellation for another UUID must not cancel it.
        if requestID == nil {
            cancelComposerTranscriptLift()
            input.mutationLanding = nil
            stopStreamMotion(reason: reason, preserveVisible: !input.driver.externalViewportMotion)
        }
        guard let active = command, requestID == nil || requestID == active.id else { return }
        stopSendScroll()
        input.mutationLanding = nil
        // Remove the completion before stopping UIKit: stopping can synchronously
        // invoke its completion. Only the saved command is resumed, once.
        command = nil
        let currentAnimator = animator; animator = nil
        let stopsNativeAnimation = nativeAnimatedCommandID == active.id
        nativeAnimatedCommandID = nil
        // Clear the command identity before UIKit can deliver a stop callback.
        if stopsNativeAnimation {
            collection.setContentOffset(collection.contentOffset, animated: false)
        }
        if input.driver.controller === self, input.driver.positionCommandID == active.id {
            input.driver.positionCommandID = nil; input.driver.target = nil
            input.driver.followBottomContentChanges = false
        }
        #if DEBUG
        recordEvent("cancel", commandID: active.id, target: active.target,
                    extra: ["reason": reason, "completedSuccessfully": false])
        #endif
        if let currentAnimator, currentAnimator.state == .active {
            currentAnimator.stopAnimation(false); currentAnimator.finishAnimation(at: .current)
            // Finishing at the presentation position changes bounds without
            // invalidating UICollectionView's endpoint-only visible-cell range.
            if input.driver.controller === self, collection.window != nil {
                layout.invalidateLayout()
                collection.layoutIfNeeded()
            }
        }
        active.completion(false)
        refreshPhase()
    }

    fileprivate func beginRowResize(requestID: UUID, rowID: UUID,
                                    anchor: NativeChatRowResizeAnchor) -> Bool {
        guard input.driver.controller === self, !detached, collection.window != nil,
              command == nil, input.driver.positionCommandID == nil,
              !input.driver.externalViewportMotion, !touching, !userGesture,
              !collection.isTracking, !collection.isDragging, !collection.isDecelerating,
              let row = rowByID[rowID], row.isMessage,
              layout.isMeasured(.init(id: rowID, revision: row.revision)),
              let frame = layout.frame(for: rowID) else { return false }
        let target: NativeChatScrollTarget
        switch anchor {
        case .top: target = .rowTop(rowID, frame.minY - collection.contentOffset.y)
        case .bottom: target = .rowBottom(rowID, frame.maxY - collection.contentOffset.y)
        case .transcriptBottom: target = .bottom
        }
        input.driver.beginCommand(target, id: requestID)
        return true
    }

    fileprivate func scroll(to target: NativeChatScrollTarget, duration: TimeInterval?,
                            timing: NativeChatScrollTiming, requestID: UUID,
                            completion: @escaping (Bool) -> Void) {
        cancelCommand(reason: "superseded")
        guard input.driver.controller === self, isViewLoaded, !detached else { completion(false); return }
        if case .bottom = target, input.holdsAutomaticBottomFollow,
           !input.driver.externalViewportMotion,
           timing != .system, timing != .send, let duration, duration > 0,
           let last = rows.last,
           !layout.isMeasured(.init(id: last.id, revision: last.revision)),
           let estimatedY = layout.offset(for: target), estimatedY.isFinite {
            // Size the send's reserved reply before committing the animation.
            // UICollectionView only self-sizes cells in its destination bounds.
            // Both layout passes finish synchronously without presenting that
            // temporary viewport; the animation retains the original origin.
            let origin = collection.contentOffset
            UIView.performWithoutAnimation {
                collection.setContentOffset(CGPoint(x: origin.x, y: estimatedY), animated: false)
                collection.layoutIfNeeded()
                collection.setContentOffset(origin, animated: false)
                collection.layoutIfNeeded()
            }
        }
        guard let y = layout.offset(for: target), y.isFinite else { completion(false); return }
        #if DEBUG
        recordEvent("commandBefore", commandID: requestID, target: target,
                    extra: ["targetOffsetY": y, "duration": duration ?? 0, "timing": timing.rawValue])
        #endif
        // A programmatic command can replace deceleration without delivering
        // didEndDecelerating. Retire that gesture at the ownership handoff,
        // while preserving any real contact that can interrupt this command.
        let pan = collection.panGestureRecognizer
        if !collection.isTracking, !collection.isDragging, pan.numberOfTouches == 0,
           pan.state != .began, pan.state != .changed {
            userGesture = false
        }
        input.driver.beginCommand(target, id: requestID)
        command = (requestID, target, completion, false)
        let drivenDuration: TimeInterval? = {
            if timing == .edge, input.streamingTailID == nil,
               !UIAccessibility.isReduceMotionEnabled {
                let viewport = max(1, collection.bounds.height
                    - collection.adjustedContentInset.top - collection.adjustedContentInset.bottom)
                let screens = abs(collection.contentOffset.y - y) / viewport
                // Keep nearby navigation on its existing UIKit trajectory.
                // Add a modest distance allowance without making long edge
                // trips feel like a wait. Keep the same continuous trajectory;
                // newly measured destinations can still need a short settling
                // segment. Streaming keeps its system-scroll/follow handoff.
                if screens > 1.5 {
                    return min(0.6, 0.32 + 0.06 * sqrt(Double(screens - 1.5)))
                }
            }
            if timing == .send, let duration, duration.isFinite, duration > 0 {
                switch target {
                case .bottom: return duration
                case .readingTurn: return duration
                default: break
                }
            }
            return nil
        }()
        if let duration = drivenDuration, abs(collection.contentOffset.y - y) > 0.5 {
            sendScrollTrajectory = NativeChatSendTrajectory(
                origin: collection.contentOffset.y, destination: y,
                start: CACurrentMediaTime(), duration: duration, target: target)
            let link = CADisplayLink(target: self, selector: #selector(advanceSendScroll(_:)))
            if (collection.window?.screen.maximumFramesPerSecond ?? 60) >= 120 {
                link.preferredFrameRateRange = CAFrameRateRange(
                    minimum: 80, maximum: 120, preferred: 120
                )
            }
            sendScrollLink = link
            link.add(to: .main, forMode: .common)
            refreshPhase()
        } else if timing == .system || timing == .send || timing == .edge,
                  abs(collection.contentOffset.y - y) > 0.5 {
            // UIScrollView updates the logical viewport while moving, allowing
            // UICollectionView to prepare only the cells currently on screen.
            nativeAnimatedCommandID = requestID
            collection.setContentOffset(CGPoint(x: collection.contentOffset.x, y: y), animated: true)
            refreshPhase()
        } else if let duration, duration.isFinite, duration > 0,
                  let animator = timing.animator(duration: duration) {
            animator.addAnimations { [weak self] in self?.collection.contentOffset.y = y }
            self.animator = animator
            animator.addCompletion { [weak self] position in
                guard let self, self.command?.id == requestID else { return }
                self.animator = nil
                if position == .end {
                    self.command?.animationFinished = true
                    self.scheduleEmission()
                } else {
                    self.finishCommand(requestID, success: false, reason: "animatorInterrupted")
                }
                self.refreshPhase()
            }
            animator.startAnimation(); refreshPhase()
        } else {
            collection.setContentOffset(CGPoint(x: collection.contentOffset.x, y: y), animated: false)
            command?.animationFinished = true
            scheduleEmission()
        }
    }

    private func finishCommand(_ requestID: UUID, success: Bool, reason: String) {
        guard let active = command, active.id == requestID else { return }
        stopSendScroll()
        command = nil
        if nativeAnimatedCommandID == requestID { nativeAnimatedCommandID = nil }
        if input.driver.controller === self, input.driver.positionCommandID == requestID {
            input.driver.positionCommandID = nil
            if !success {
                input.driver.target = nil; input.driver.followBottomContentChanges = false
            } else {
                switch active.target {
                case .row, .rowBottom, .rowTop, .readingTurn: input.driver.target = nil
                case .top, .bottom: break
                }
            }
        }
        #if DEBUG
        recordEvent("commandComplete", commandID: requestID, target: active.target,
                    extra: ["completedSuccessfully": success, "reason": reason])
        #endif
        #if DEBUG
        FullMotionProbe.event("native-command-finish", scroll: collection, extra: [
            "success": success, "reason": reason, "desired": layout.offset(for: active.target) ?? -999,
            "target": String(describing: active.target)])
        #endif
        active.completion(success)
    }

    private func completeCommandIfReady(_ geometry: NativeChatScrollGeometry, sampledCommandID: UUID?) {
        // Geometry callbacks may synchronously start or replace a command.
        // Its completion must use the next publication, not the snapshot from
        // before that callback moved the viewport. The command schedules it.
        guard let command, command.id == sampledCommandID, command.animationFinished else { return }
        guard input.driver.controller === self else {
            finishCommand(command.id, success: false, reason: "ownerChanged")
            return
        }
        guard geometry.publicationID == input.publicationID,
              geometry.sessionID == input.sessionID,
              geometry.contentOffset == collection.contentOffset,
              geometry.contentSize == collection.contentSize,
              geometry.containerSize == collection.bounds.size,
              geometry.contentInsets == collection.adjustedContentInset else { return }
        switch command.target {
        case let .row(id, _), let .rowBottom(id, _), let .rowTop(id, _), let .readingTurn(id):
            guard let row = rowByID[id] else {
                finishCommand(command.id, success: false, reason: "targetRemoved")
                return
            }
            guard layout.isMeasured(.init(id: id, revision: row.revision)), geometry.frames[id] != nil else { return }
        case .top, .bottom: break
        }
        if case .bottom = command.target {
            // A temporary estimated bottom is not a completed landing. A real
            // auxiliary footer must also be measured before acknowledging it.
            if let last = rows.last {
                guard layout.isMeasured(.init(id: last.id, revision: last.revision)) else { return }
            }
            if let lastMessage = rows.last(where: \.isMessage) {
                guard geometry.frames[lastMessage.id] != nil else { return }
            }
        }
        guard let desired = layout.offset(for: command.target) else {
            finishCommand(command.id, success: false, reason: "targetUnavailable")
            return
        }
        let atTarget = abs(geometry.contentOffset.y - desired) <= 1
        finishCommand(command.id, success: atTarget, reason: atTarget ? "nativeCompleted" : "targetNotReached")
    }

    #if DEBUG
    /// Fixture-only, bounded stage records. These sample input application, not
    /// the earlier AppModel mutation or the exact physical send-button event.
    private func recordEvent(_ stage: String, commandID: UUID? = nil,
                             target: NativeChatScrollTarget? = nil, extra: [String: Any] = [:]) {
        guard !FullMotionCostProbe.enabled, input.debugWindow != nil, isViewLoaded else { return }
        func rect(_ value: CGRect) -> [String: CGFloat] {
            ["x": value.minX, "y": value.minY, "width": value.width, "height": value.height]
        }
        func finite(_ value: CGRect) -> Bool {
            value.minX.isFinite && value.minY.isFinite && value.width.isFinite && value.height.isFinite
        }
        let sample = geometry()
        var windowFrames: [String: [String: CGFloat]] = [:]
        var presentationFrames: [String: [String: CGFloat]] = [:]
        var presentationViewportFrames: [String: [String: CGFloat]] = [:]
        var presentationValid: [String: Bool] = [:]
        var hosts: [String: Any] = [:]
        for case let cell as NativeChatCell in collection.visibleCells {
            guard let key = cell.configuredKey, rowByID[key.id]?.isMessage == true else { continue }
            let id = key.id.uuidString
            let matchesRevision = rowByID[key.id]?.revision == key.revision
            hosts[id] = ["frame": rect(cell.frame.offsetBy(dx: -collection.contentOffset.x, dy: -collection.contentOffset.y)),
                         "revisionMatches": matchesRevision, "measured": layout.isMeasured(key),
                         "hasWindow": cell.window != nil]
            presentationValid[id] = false
            guard let local = cell.messageLocalFrame, let window = cell.window else { continue }
            let model = cell.contentView.convert(local, to: window)
            if finite(model) { windowFrames[id] = rect(model) }
            guard let source = cell.contentView.layer.presentation(),
                  let windowLayer = window.layer.presentation(),
                  let viewportLayer = collection.layer.presentation() else { continue }
            let shown = source.convert(local, to: windowLayer)
            let viewport = source.convert(local, to: viewportLayer)
                .offsetBy(dx: -viewportLayer.bounds.minX, dy: -viewportLayer.bounds.minY)
            guard finite(shown), finite(viewport) else { continue }
            presentationFrames[id] = rect(shown)
            presentationViewportFrames[id] = rect(viewport)
            presentationValid[id] = true
        }
        eventSequence &+= 1
        var event: [String: Any] = [
            "sequence": eventSequence, "stage": stage, "uptime": ProcessInfo.processInfo.systemUptime,
            "scrollViewIdentity": String(describing: ObjectIdentifier(collection)),
            "session": String(describing: input.sessionID), "publication": String(describing: input.publicationID),
            "offsetY": sample.contentOffset.y, "contentHeight": sample.contentSize.height,
            "viewportHeight": sample.containerSize.height, "insetTop": sample.contentInsets.top,
            "insetBottom": sample.contentInsets.bottom, "tracking": collection.isTracking,
            "dragging": collection.isDragging, "decelerating": collection.isDecelerating,
            "rowIDs": rows.filter(\.isMessage).map { $0.id.uuidString },
            "frames": Dictionary(uniqueKeysWithValues: sample.frames.map { ($0.key.uuidString, rect($0.value)) }),
            "windowFrames": windowFrames, "presentationFrames": presentationFrames,
            "presentationViewportFrames": presentationViewportFrames,
            "presentationValid": presentationValid, "hostFrames": hosts,
            "frameCoordinates": "inner-message-viewport", "presentationCoordinates": "inner-message-window"
        ]
        if let commandID { event["commandID"] = commandID.uuidString }
        if let target {
            switch target {
            case .top: event["target"] = "top"
            case .bottom: event["target"] = "bottom"
            case let .rowBottom(id, bottomY):
                event["target"] = id.uuidString; event["targetBottomY"] = bottomY
            case let .readingTurn(id):
                event["target"] = id.uuidString; event["readingTurn"] = true
            case let .rowTop(id, topY):
                event["target"] = id.uuidString; event["targetTopY"] = topY
            case let .row(id, anchor):
                event["target"] = id.uuidString; event["targetAnchorY"] = anchor.y
            }
        }
        event.merge(extra, uniquingKeysWith: { _, new in new })
        if ["commandBefore", "commandComplete", "cancel"].contains(stage) {
            FullMotionLandingProbe.record(event)
        }
        sendOriginEvents.append(event)
        if sendOriginEvents.count > 64 {
            droppedEventCount += sendOriginEvents.count - 64
            sendOriginEvents.removeFirst(sendOriginEvents.count - 64)
        }
        scheduleEmission()
    }
    #endif

    #if DEBUG
    private func updateAccessibility(_ geometry: NativeChatScrollGeometry) {
        guard input.debugWindow != nil,
              !FullMotionCostProbe.quiet || FullMotionCostProbe.active == nil else { return }
        func rect(_ frame: CGRect) -> [String: CGFloat] { ["x": frame.minX, "y": frame.minY, "width": frame.width, "height": frame.height] }
        let maxY = max(-geometry.contentInsets.top, geometry.contentSize.height - geometry.containerSize.height + geometry.contentInsets.bottom)
        var value: [String: Any] = [
            "offsetY": geometry.contentOffset.y, "contentHeight": geometry.contentSize.height,
            "viewportHeight": geometry.containerSize.height, "adjustedInsetTop": geometry.contentInsets.top,
            "adjustedInsetBottom": geometry.contentInsets.bottom, "bottomGap": maxY - geometry.contentOffset.y,
            "count": rows.count, "generation": layout.generation,
            "visibleIDs": geometry.frames.keys.map(\.uuidString).sorted(),
            "frames": Dictionary(uniqueKeysWithValues: geometry.frames.map { ($0.key.uuidString, rect($0.value)) }),
            "bottomSpacerFrame": rect(geometry.bottomSpacerFrame), "publication": String(describing: geometry.publicationID),
            "session": String(describing: geometry.sessionID), "tracking": collection.isTracking,
            "dragging": collection.isDragging, "decelerating": collection.isDecelerating
        ]
        if let window = input.debugWindow { value["start"] = window.start; value["end"] = window.end; value["total"] = window.total }
        if let lastBatch { value["lastBatch"] = lastBatch }
        value["motion"] = FullMotionProbe.snapshot
        value["streamingTail"] = input.streamingTailID?.uuidString ?? ""
        value["bottomPinned"] = input.driver.positionIsBottomPinned
        value["externalMotion"] = input.driver.externalViewportMotion
        value["activeCommand"] = command != nil
        value["bottomLandingValidationPending"] = input.driver.bottomLandingValidationID != nil
        value["navigationEvents"] = FullMotionLandingProbe.events
        value["sendOriginEvents"] = sendOriginEvents
        value["sendOriginEventsDropped"] = droppedEventCount
        if JSONSerialization.isValidJSONObject(value), let data = try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys]), let text = String(data: data, encoding: .utf8) {
            collection.accessibilityValue = text
        }
    }
    #endif
}

// The signed phone experiment uses the same route as the simulator candidate,
// without launch arguments. Ordinary builds keep their established behavior.
@MainActor enum NativeStreamMotionConfiguration {
    #if STREAM_HEIGHT_PHONE_CANDIDATE
    static let enabled = true
    static let readsCurrentNavigationGeometry = true
    #elseif DEBUG
    static let enabled = ProcessInfo.processInfo.arguments.contains("-fullMotionCandidate")
    static let readsCurrentNavigationGeometry = ProcessInfo.processInfo.arguments.contains("-fullMotionFreshNavigation")
    #else
    static let enabled = false
    static let readsCurrentNavigationGeometry = false
    #endif
}

#if DEBUG
// Read-only attribution of the live tail against the actual composer frame.
@MainActor enum StreamOcclusionProbe {
    static let enabled = ProcessInfo.processInfo.arguments.contains("-streamOcclusion")
    static var composerFrame: CGRect = .zero
}

// Isolated simulator diagnostics, absent from the frozen product source.
@MainActor private final class FullMotionProbe: NSObject {
    static let shared = FullMotionProbe()
    static let candidateEnabled = ProcessInfo.processInfo.arguments.contains("-fullMotionCandidate")
    static let hideTopEdge = ProcessInfo.processInfo.arguments.contains("-fullMotionHideTopEdge")
    static var mode: String { candidateEnabled ? "candidate" : "baseline" }
    static var snapshot: [String: Any] {
        ["mode": mode, "hideTopEdge": hideTopEdge, "cpuRuns": FullMotionCostProbe.results, "starts": shared.starts, "stops": shared.stops,
         "samples": shared.samples, "animatedSamples": shared.animatedSamples,
         "maxLag": shared.maxLag, "maxUncoveredTop": shared.maxUncoveredTop,
         "events": Array(shared.events.suffix(50))]
    }
    var tailFrame: (() -> CGRect?)?
    var occlusionState: (() -> [String: Any])?
    var streaming = false
    var nativeViewportMotion = false
    weak var scroll: UIScrollView?
    var link: CADisplayLink?
    var events: [[String: Any]] = []
    var frames: [[String: Any]] = []
    var starts = 0, stops = 0, samples = 0, animatedSamples = 0
    var maxLag = 0.0, maxUncoveredTop = 0.0
    static func attach(_ scroll: UIScrollView) {
        shared.scroll = scroll
        if #available(iOS 26.0, *), hideTopEdge { scroll.topEdgeEffect.isHidden = true }
        guard !FullMotionCostProbe.enabled, shared.link == nil else { return }
        let link = CADisplayLink(target: shared, selector: #selector(tick))
        shared.link = link; link.add(to: .main, forMode: .common)
    }
    static func event(_ name: String, scroll: UIScrollView, extra: [String: Any] = [:]) {
        shared.scroll = scroll
        if name == "start" { shared.starts += 1; FullMotionCostProbe.animations += 1 }
        if name == "stop" { shared.stops += 1 }
        if FullMotionCostProbe.enabled { return }
        var value: [String: Any] = ["event": name, "t": ProcessInfo.processInfo.systemUptime,
            "offset": scroll.contentOffset.y,
            "shown": scroll.layer.presentation()?.bounds.origin.y ?? scroll.contentOffset.y]
        value.merge(extra, uniquingKeysWith: { _, new in new })
        shared.events.append(value)
        if shared.events.count > 4000 { shared.events.removeFirst(1000) }
    }
    @objc func tick() {
        guard let scroll, scroll.window != nil else { return }
        samples += 1
        let animated = nativeViewportMotion
        let shown = scroll.layer.presentation()?.bounds.origin.y ?? scroll.contentOffset.y
        let lag = abs(scroll.contentOffset.y - shown)
        let top = shown + scroll.adjustedContentInset.top
        let cells = (scroll as? UICollectionView)?.visibleCells ?? []
        let first = cells.map(\.frame.minY).min() ?? top
        let hole = max(0, first - top)
        if animated {
            animatedSamples += 1; maxLag = max(maxLag, lag)
            maxUncoveredTop = max(maxUncoveredTop, hole)
        }
        let tail = tailFrame?()
        var frame: [String: Any] = ["streaming": streaming, "tailHeight": tail?.height ?? 0,
            "tailTop": (tail?.minY ?? 0) - shown, "tailBottom": (tail?.maxY ?? 0) - shown,
            "t": ProcessInfo.processInfo.systemUptime, "offset": scroll.contentOffset.y,
            "shown": shown, "height": scroll.contentSize.height, "viewport": scroll.bounds.height,
            "insetBottom": scroll.adjustedContentInset.bottom, "insetTop": scroll.adjustedContentInset.top,
            "animated": animated, "tracking": scroll.isTracking, "dragging": scroll.isDragging,
            "holeTop": hole, "cellCount": cells.count,
            "keys": scroll.layer.animationKeys() ?? []]
        if StreamOcclusionProbe.enabled, let state = occlusionState?() {
            frame.merge(state, uniquingKeysWith: { _, new in new })
        }
        frames.append(frame)
        if frames.count > 20000 { frames.removeFirst(5000) }
        if samples % 60 == 0 { flush() }
    }
    func flush() {
        let args = ProcessInfo.processInfo.arguments
        guard let i = args.firstIndex(of: "-fullMotionRun"), i + 1 < args.count else { return }
        let path = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("full-motion-\(args[i + 1]).json")
        let value: [String: Any] = ["summary": Self.snapshot, "events": events, "frames": frames]
        if let data = try? JSONSerialization.data(withJSONObject: value) { try? data.write(to: path, options: .atomic) }
    }
}

// Measurement-only. No display link or periodic file write in this mode.
import Darwin
@MainActor private enum FullMotionCostProbe {
    static let enabled = ProcessInfo.processInfo.arguments.contains("-fullMotionLean")
    static let quiet = ProcessInfo.processInfo.arguments.contains("-fullMotionQuietCost")
    static var inputUpdates = 0, layouts = 0, animations = 0
    static var active: UUID?
    static var awaitingFinalGeometry = false
    static var startCPU = 0.0, started = 0.0
    static var startUpdates = 0, startLayouts = 0, startAnimations = 0
    static var results: [[String: Any]] = []
    static func cpu() -> Double {
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        return Double(usage.ru_utime.tv_sec + usage.ru_stime.tv_sec)
            + Double(usage.ru_utime.tv_usec + usage.ru_stime.tv_usec) / 1_000_000
    }
    static func input(_ tail: UUID?) {
        guard enabled else { return }
        if let tail, active == nil {
            active = tail; awaitingFinalGeometry = false
            StreamLayoutWorkProbe.begin()
            startCPU = cpu(); started = ProcessInfo.processInfo.systemUptime
            startUpdates = inputUpdates; startLayouts = layouts; startAnimations = animations
        }
        inputUpdates += 1
        if tail == nil, active != nil { awaitingFinalGeometry = true }
    }
    static func finishIfReady(_ ready: Bool, height: CGFloat, gap: CGFloat) {
        guard enabled, active != nil, awaitingFinalGeometry, ready else { return }
        let used = cpu() - startCPU
        results.append(["cpuSeconds": used, "elapsed": ProcessInfo.processInfo.systemUptime - started,
            "inputUpdates": inputUpdates - startUpdates, "layouts": layouts - startLayouts,
            "animationStarts": animations - startAnimations, "finalHeight": height, "finalGap": gap,
            "layoutWork": StreamLayoutWorkProbe.finish(),
            "scope": "First streaming input to measured EOF native geometry. App process CPU only; no GPU or power measurement."])
        active = nil; awaitingFinalGeometry = false
        FullMotionProbe.shared.flush()
    }
}

// Bounded simulator-only observation. It never scrolls, lays out, or schedules work.
@MainActor enum FullMotionLandingProbe {
    static var events: [[String: Any]] = []
    static var boundaryUsed = false
    static func boundaryMode() -> String? {
        guard !boundaryUsed else { return nil }
        let args = ProcessInfo.processInfo.arguments
        guard let index = args.firstIndex(of: "-navigationBoundary"), index + 1 < args.count else { return nil }
        boundaryUsed = true
        return args[index + 1]
    }
    static func record(_ value: [String: Any]) {
        guard ProcessInfo.processInfo.arguments.contains("-fullMotionFreshNavigation"),
              events.count < 100 else { return }
        var event = value
        event["uptime"] = ProcessInfo.processInfo.systemUptime
        events.append(event)
        if let data = try? JSONSerialization.data(withJSONObject: events, options: [.sortedKeys]),
           let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first {
            try? data.write(to: documents.appendingPathComponent("full-motion-landing.json"), options: .atomic)
        }
    }
}

#endif

#if DEBUG
/// Opt-in, bounded counters for composer A/B runs. No timer, observation or I/O.
/// Scope times are inclusive main-thread wall time, not process CPU or GPU FPS.
@MainActor enum ComposerLayoutWorkProbe {
    static let enabled = ProcessInfo.processInfo.arguments.contains("-composerLayoutProbe")
    static let legacy = enabled && ProcessInfo.processInfo.arguments.contains("-composerLayoutLegacy")
    private(set) static var counts: [String: Int] = [:]
    private(set) static var milliseconds: [String: Double] = [:]
    private(set) static var maxima: [String: Double] = [:]
    static func reset() {
        counts.removeAll(keepingCapacity: true)
        milliseconds.removeAll(keepingCapacity: true)
        maxima.removeAll(keepingCapacity: true)
    }
    static func hit(_ key: String) {
        guard enabled else { return }
        counts[key, default: 0] += 1
    }
    static func items(_ count: Int) {
        guard enabled else { return }
        counts["layout.invalidatedItems", default: 0] += count
    }
    static func beginScope() -> CFTimeInterval? { enabled ? CACurrentMediaTime() : nil }
    static func endScope(_ key: String, start: CFTimeInterval?) {
        guard let start else { return }
        let elapsed = (CACurrentMediaTime() - start) * 1000
        hit(key)
        milliseconds[key, default: 0] += elapsed
        maxima[key] = max(maxima[key, default: 0], elapsed)
    }
}
#endif

// Local attribution only: enabled explicitly, accumulated during the CPU probe,
// and written once at EOF. Counters never change layout or scrolling policy.
@MainActor enum StreamLayoutWorkProbe {
    #if DEBUG
    static let enabled = ProcessInfo.processInfo.arguments.contains("-streamLayoutWork")
    #else
    static let enabled = false
    #endif
    private static var active = false
    private static var counts: [String: Int] = [:]
    static func begin() {
        guard enabled else { return }
        counts.removeAll(keepingCapacity: true); active = true
    }
    static func hit(_ name: String) {
        guard enabled, active else { return }
        counts[name, default: 0] += 1
    }
    static func finish() -> [String: Int] {
        active = false
        return counts
    }
}

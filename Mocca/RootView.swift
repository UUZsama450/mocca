import CoreTransferable
import Observation
import PhotosUI
import QuartzCore
import QuickLook
import SwiftUI
import Combine
import UIKit

struct MessageInlineActionAdmission: Sendable {
    var allowsAction: @MainActor @Sendable () -> Bool = { true }
}

private struct MessageInlineActionAdmissionKey: EnvironmentKey {
    static let defaultValue = MessageInlineActionAdmission()
}

extension EnvironmentValues {
    var messageInlineActionAdmission: MessageInlineActionAdmission {
        get { self[MessageInlineActionAdmissionKey.self] }
        set { self[MessageInlineActionAdmissionKey.self] = newValue }
    }
}

struct VersionFlashTextContext: Hashable, Sendable {
    let conversationID: UUID
    let request: Int
    let messageID: UUID
    let version: Int
    let versionGroupKey: String
    let isTail: Bool

    var traceSummary: String {
        "conv=\(VersionFlashTrace.identifierToken(conversationID))"
            + " req=\(request)"
            + " msg=\(VersionFlashTrace.identifierToken(messageID))"
            + " ver=\(version)"
            + " group=\(VersionFlashTrace.opaqueToken(versionGroupKey))"
            + " tail=\(isTail)"
    }
}

/// A bounded, launch-argument-only trace for the single-frame long/short
/// response switch. The default path performs only a static Boolean check.
/// When enabled, events are buffered in memory and emitted after the sampled
/// window so console I/O cannot contend with the drawer animation itself.
enum VersionFlashTrace {
    #if DEBUG || TOP_EDGE_DIAGNOSTICS
    static let isEnabled = ProcessInfo.processInfo.arguments.contains(
        "-diagnoseVersionFlash"
    )
    #else
    static let isEnabled = false
    #endif

    private enum Item: Sendable {
        case event(timestamp: TimeInterval, message: String)
    }

    private final class Session {
        let sequence: Int
        let startedAt: TimeInterval
        let deadline: TimeInterval
        var items: [Item]
        var onceKeys: Set<String>
        var droppedEventCount = 0

        init(
            sequence: Int,
            startedAt: TimeInterval,
            deadline: TimeInterval,
            initialItem: Item
        ) {
            self.sequence = sequence
            self.startedAt = startedAt
            self.deadline = deadline
            var items: [Item] = []
            items.reserveCapacity(VersionFlashTrace.maximumEventCount)
            items.append(initialItem)
            self.items = items
            var onceKeys = Set<String>()
            onceKeys.reserveCapacity(64)
            self.onceKeys = onceKeys
        }
    }

    private struct Snapshot: Sendable {
        let sequence: Int
        let startedAt: TimeInterval
        let reason: String
        let items: [Item]
        let droppedEventCount: Int
    }

    private static let sampleDuration: TimeInterval = 0.9
    private static let maximumEventCount = 160
    private static let outputChunkLimit = 3_000
    private static let lock = NSLock()
    private static let identityLock = NSLock()
    nonisolated(unsafe) private static var nextSequence = 0
    nonisolated(unsafe) private static var nextHostToken = 0
    nonisolated(unsafe) private static var activeSession: Session?
    nonisolated(unsafe) private static var identifierTokens: [UUID: Int] = [:]
    nonisolated(unsafe) private static var opaqueTokens: [String: Int] = [:]
    nonisolated(unsafe) private static var nextIdentifierToken = 0
    nonisolated(unsafe) private static var nextOpaqueToken = 0

    static func begin(oldConversationID: UUID, targetConversationID: UUID) {
        guard isEnabled else { return }
        identityLock.lock()
        identifierTokens.removeAll(keepingCapacity: true)
        opaqueTokens.removeAll(keepingCapacity: true)
        nextIdentifierToken = 0
        nextOpaqueToken = 0
        identityLock.unlock()
        let oldToken = identifierToken(oldConversationID)
        let targetToken = identifierToken(targetConversationID)
        let now = ProcessInfo.processInfo.systemUptime
        lock.lock()
        let previous = snapshotLocked(reason: "superseded")
        nextSequence &+= 1
        let sequence = nextSequence
        activeSession = Session(
            sequence: sequence,
            startedAt: now,
            deadline: now + sampleDuration,
            initialItem: .event(
                timestamp: now,
                message: "TAP"
                    + " old=\(oldToken)"
                    + " target=\(targetToken)"
            )
        )
        lock.unlock()
        emit(previous)

        DispatchQueue.global(qos: .utility).asyncAfter(
            deadline: .now() + sampleDuration + 0.05
        ) {
            flushIfCurrent(sequence: sequence, reason: "windowComplete")
        }
    }

    static func record(_ message: @autoclosure () -> String) {
        guard isEnabled else { return }
        lock.lock()
        guard let session = activeSession else {
            lock.unlock()
            return
        }
        let now = ProcessInfo.processInfo.systemUptime
        guard now <= session.deadline else {
            lock.unlock()
            return
        }
        appendLocked(
            .event(timestamp: now, message: message()),
            to: session
        )
        lock.unlock()
    }

    static func recordOnce(
        _ key: @autoclosure () -> String,
        _ message: @autoclosure () -> String
    ) {
        guard isEnabled else { return }
        lock.lock()
        guard let session = activeSession else {
            lock.unlock()
            return
        }
        let now = ProcessInfo.processInfo.systemUptime
        guard now <= session.deadline else {
            lock.unlock()
            return
        }
        let resolvedKey = key()
        guard session.onceKeys.insert(resolvedKey).inserted else {
            lock.unlock()
            return
        }
        appendLocked(
            .event(timestamp: now, message: message()),
            to: session
        )
        lock.unlock()
    }

    static func allocateHostToken() -> Int? {
        guard isEnabled else { return nil }
        identityLock.lock()
        nextHostToken &+= 1
        let token = nextHostToken
        identityLock.unlock()
        return token
    }

    static func identifierToken(_ id: UUID) -> String {
        guard isEnabled else { return "off" }
        identityLock.lock()
        defer { identityLock.unlock() }
        if let token = identifierTokens[id] {
            return "i\(token)"
        }
        nextIdentifierToken &+= 1
        let token = nextIdentifierToken
        identifierTokens[id] = token
        return "i\(token)"
    }

    static func opaqueToken(_ value: String) -> String {
        guard isEnabled else { return "off" }
        identityLock.lock()
        defer { identityLock.unlock() }
        if let token = opaqueTokens[value] {
            return "s\(token)"
        }
        nextOpaqueToken &+= 1
        let token = nextOpaqueToken
        opaqueTokens[value] = token
        return "s\(token)"
    }

    private static func appendLocked(
        _ item: Item,
        to session: Session
    ) {
        guard session.items.count < maximumEventCount else {
            session.droppedEventCount &+= 1
            return
        }
        session.items.append(item)
    }

    private static func flushIfCurrent(sequence: Int, reason: String) {
        guard isEnabled else { return }
        lock.lock()
        let snapshot: Snapshot?
        if activeSession?.sequence == sequence {
            snapshot = snapshotLocked(reason: reason)
        } else {
            snapshot = nil
        }
        lock.unlock()
        emit(snapshot)
    }

    private static func snapshotLocked(reason: String) -> Snapshot? {
        guard let session = activeSession else { return nil }
        activeSession = nil
        return Snapshot(
            sequence: session.sequence,
            startedAt: session.startedAt,
            reason: reason,
            items: session.items,
            droppedEventCount: session.droppedEventCount
        )
    }

    private static func emit(_ snapshot: Snapshot?) {
        guard let snapshot else { return }
        DispatchQueue.global(qos: .utility).async {
            emitSynchronously(snapshot)
        }
    }

    private static func emitSynchronously(_ snapshot: Snapshot) {
        var lines = [
            "session=\(snapshot.sequence)"
                + " reason=\(snapshot.reason)"
                + " events=\(snapshot.items.count)"
                + " dropped=\(snapshot.droppedEventCount)"
        ]
        lines.append(contentsOf: snapshot.items.map { item in
            switch item {
            case let .event(timestamp, message):
                let elapsed = max(0, timestamp - snapshot.startedAt) * 1_000
                return "dt_ms=\(String(format: "%.3f", elapsed)) \(message)"
            }
        })

        var chunks: [String] = []
        var current = ""
        for line in lines {
            let candidate = current.isEmpty ? line : current + "\n" + line
            if candidate.utf8.count > outputChunkLimit, !current.isEmpty {
                chunks.append(current)
                current = line
            } else {
                current = candidate
            }
        }
        if !current.isEmpty {
            chunks.append(current)
        }
        for (index, chunk) in chunks.enumerated() {
            NSLog(
                "[version-flash] part=%d/%d %@",
                index + 1,
                chunks.count,
                chunk
            )
        }
    }
}

private enum RegenerationViewportTransitionFeature {
    static let isEnabled = !ProcessInfo.processInfo.arguments.contains(
        "-disableRegenerationViewportTransition"
    )
}

@MainActor
private enum ChatBottomTrace {
    #if DEBUG || TOP_EDGE_DIAGNOSTICS
    static let enabled = ProcessInfo.processInfo.arguments.contains("-diagnoseChatBottom")
    #else
    static let enabled = false
    #endif
    private static var eventSequence = 0
    private static var keyboardCycle = 0
    private static var isKeyboardCycleActive = false

    static func log(_ message: @autoclosure () -> String) {
        guard enabled else { return }
        eventSequence &+= 1
        let uptime = ProcessInfo.processInfo.systemUptime
        NSLog(
            "[chat-bottom] %@",
            "t=\(String(format: "%.6f", uptime))"
                + " seq=\(eventSequence)"
                + " cycle=\(keyboardCycle) "
                + message()
        )
    }

    static func beginKeyboardCycleIfNeeded() {
        guard enabled, !isKeyboardCycleActive else { return }
        keyboardCycle &+= 1
        isKeyboardCycleActive = true
        log("KEYBOARD_CYCLE_BEGIN")
    }

    static func finishKeyboardCycleIfNeeded() {
        guard enabled, isKeyboardCycleActive else { return }
        log("KEYBOARD_CYCLE_END")
        isKeyboardCycleActive = false
    }

    static func shortID(_ id: UUID) -> String {
        String(id.uuidString.prefix(5))
    }

    static func remaining(until date: Date?) -> String {
        guard let date else { return "nil" }
        return String(format: "%.3f", date.timeIntervalSinceNow)
    }

    static func remaining(until date: Date) -> String {
        String(format: "%.3f", date.timeIntervalSinceNow)
    }
}

#if DEBUG || TOP_EDGE_DIAGNOSTICS
private struct DrawerFrameTraceSample: Sendable {
    let interval: Double
    let expectedInterval: Double
    let headroom: Double
}

private struct DrawerFrameTraceSnapshot: Sendable {
    let sequence: Int
    let reason: String
    let startProgress: Double
    let logicalStartProgress: Double
    let finalProgress: Double?
    let duration: Double
    let maximumFramesPerSecond: Int
    let touchSampleCount: Int
    let samples: [DrawerFrameTraceSample]
}

private enum DrawerFrameTraceFormatter {
    private struct Metrics {
        let intervalCount: Int
        let budgetMedian: Double?
        let intervalMedian: Double?
        let intervalP95: Double?
        let intervalMaximum: Double?
        let ratioP95: Double?
        let lateCount: Int
        let estimatedMissedVSyncs: Int
        let minimumHeadroom: Double?
    }

    static func emit(_ snapshot: DrawerFrameTraceSnapshot) {
        let touchSampleCount = min(max(snapshot.touchSampleCount, 0), snapshot.samples.count)
        let touchMetrics = metrics(for: Array(snapshot.samples.prefix(touchSampleCount)))
        let settleMetrics = metrics(for: Array(snapshot.samples.dropFirst(touchSampleCount)))
        let direction: String
        if let finalProgress = snapshot.finalProgress {
            if finalProgress > snapshot.startProgress + 0.02 {
                direction = "open"
            } else if finalProgress < snapshot.startProgress - 0.02 {
                direction = "close"
            } else {
                direction = "hold"
            }
        } else {
            direction = "unknown"
        }

        let summary = "[drawer-frames]"
            + " session=\(snapshot.sequence)"
            + " reason=\(snapshot.reason)"
            + " direction=\(direction)"
            + " start_progress=\(formatted(snapshot.startProgress))"
            + " logical_start_progress=\(formatted(snapshot.logicalStartProgress))"
            + " takeover_delta=\(formatted(abs(snapshot.startProgress - snapshot.logicalStartProgress)))"
            + " duration_ms=\(formatted(snapshot.duration * 1_000))"
            + " display_max_fps=\(snapshot.maximumFramesPerSecond)"
            + formattedSection("touch", metrics: touchMetrics)
            + formattedSection("settle", metrics: settleMetrics)
        NSLog("%@", summary)
    }

    private static func metrics(for samples: [DrawerFrameTraceSample]) -> Metrics {
        let intervalMilliseconds = samples.map { $0.interval * 1_000 }.sorted()
        let budgetMilliseconds = samples.map { $0.expectedInterval * 1_000 }.sorted()
        let ratios = samples.map { $0.interval / $0.expectedInterval }.sorted()
        let headroomMilliseconds = samples.map { $0.headroom * 1_000 }
        return Metrics(
            intervalCount: samples.count,
            budgetMedian: percentile(budgetMilliseconds, fraction: 0.50),
            intervalMedian: percentile(intervalMilliseconds, fraction: 0.50),
            intervalP95: percentile(intervalMilliseconds, fraction: 0.95),
            intervalMaximum: intervalMilliseconds.last,
            ratioP95: percentile(ratios, fraction: 0.95),
            lateCount: ratios.count { $0 > 1.5 },
            estimatedMissedVSyncs: ratios.reduce(into: 0) { count, ratio in
                count += max(Int(ratio.rounded()) - 1, 0)
            },
            minimumHeadroom: headroomMilliseconds.min()
        )
    }

    private static func formattedSection(_ label: String, metrics: Metrics) -> String {
        " \(label)_intervals=\(metrics.intervalCount)"
            + " \(label)_budget_ms_med=\(formatted(metrics.budgetMedian))"
            + " \(label)_interval_ms_med=\(formatted(metrics.intervalMedian))"
            + " \(label)_interval_ms_p95=\(formatted(metrics.intervalP95))"
            + " \(label)_interval_ms_max=\(formatted(metrics.intervalMaximum))"
            + " \(label)_ratio_p95=\(formatted(metrics.ratioP95))"
            + " \(label)_late=\(metrics.lateCount)"
            + " \(label)_missed_vsync_est=\(metrics.estimatedMissedVSyncs)"
            + " \(label)_min_headroom_ms=\(formatted(metrics.minimumHeadroom))"
    }

    private static func percentile(_ sortedValues: [Double], fraction: Double) -> Double? {
        guard !sortedValues.isEmpty else { return nil }
        let position = min(max(fraction, 0), 1) * Double(sortedValues.count - 1)
        let lowerIndex = Int(position.rounded(.down))
        let upperIndex = Int(position.rounded(.up))
        guard lowerIndex != upperIndex else { return sortedValues[lowerIndex] }
        let interpolation = position - Double(lowerIndex)
        return sortedValues[lowerIndex]
            + (sortedValues[upperIndex] - sortedValues[lowerIndex]) * interpolation
    }

    private static func formatted(_ value: Double?) -> String {
        guard let value, value.isFinite else { return "nil" }
        return String(format: "%.3f", value)
    }
}

@MainActor
private final class DrawerFrameDisplayLinkTarget: NSObject {
    weak var session: DrawerFrameTraceSession?

    @objc func displayLinkDidFire(_ displayLink: CADisplayLink) {
        session?.displayLinkDidFire(displayLink)
    }
}

#endif

@MainActor
private final class DrawerHighRefreshDisplayLinkTarget: NSObject {
    @objc func displayLinkDidFire(_ displayLink: CADisplayLink) {}
}

/// Keeps one lightweight ProMotion request alive across the owned horizontal
/// drag and its settle animation. Rapid reversals reuse the same display link,
/// avoiding the diagnostic probe's per-session teardown and formatting work.
@MainActor
private enum DrawerHighRefreshLease {
    private static var displayLinkTarget: DrawerHighRefreshDisplayLinkTarget?
    private static var displayLink: CADisplayLink?
    private static var releaseTask: Task<Void, Never>?

    /// Register the refresh request once while leaving it paused. A paused
    /// display link produces no callbacks, so idle CPU and refresh behavior do
    /// not change; the next owned drag only needs to unpause the existing link.
    static func prepare() {
        guard UIScreen.main.maximumFramesPerSecond >= 120 else { return }
        guard displayLink == nil else { return }

        let target = DrawerHighRefreshDisplayLinkTarget()
        let link = CADisplayLink(
            target: target,
            selector: #selector(DrawerHighRefreshDisplayLinkTarget.displayLinkDidFire(_:))
        )
        link.preferredFrameRateRange = CAFrameRateRange(
            minimum: 80,
            maximum: 120,
            preferred: 120
        )
        link.isPaused = true
        displayLinkTarget = target
        displayLink = link
        link.add(to: .main, forMode: .common)
    }

    static func begin() {
        releaseTask?.cancel()
        releaseTask = nil
        prepare()
        guard let displayLink else { return }
        displayLink.isPaused = false

        // SwiftUI can occasionally lose onEnded when the system interrupts a
        // touch sequence. Bound the lease even on that path.
        schedulePause(after: .seconds(8))
    }

    static func releaseAfterSettle() {
        guard let displayLink, !displayLink.isPaused else { return }
        schedulePause(after: .milliseconds(700))
    }

    static func stop() {
        releaseTask?.cancel()
        releaseTask = nil
        displayLink?.invalidate()
        displayLink = nil
        displayLinkTarget = nil
    }

    private static func schedulePause(after duration: Duration) {
        releaseTask?.cancel()
        releaseTask = Task { @MainActor in
            try? await Task.sleep(for: duration)
            guard !Task.isCancelled else { return }
            displayLink?.isPaused = true
            releaseTask = nil
        }
    }
}

/// Drives the automatic drawer settle from the display's own cadence. Direct
/// finger tracking already publishes progress near 120 Hz on ProMotion; the
/// equivalent SwiftUI implicit spring was observed swapping surfaces near
/// 60 Hz even while a high-refresh lease was alive.
@MainActor
private final class DrawerSettleDisplayLinkDriver: NSObject {
    private let spring = SwiftUI.Spring(response: 0.34, dampingRatio: 0.92)
    private let settleDuration: TimeInterval = 0.560 * (0.34 / 0.42)
    private var displayLink: CADisplayLink?
    private var startedAt: CFTimeInterval?
    private var isWindowResize = false
    private var startProgress: CGFloat = 0
    private var targetProgress: CGFloat = 0
    private var onProgress: ((CGFloat) -> Void)?
    private var onCompletion: (() -> Void)?

    var activeTargetProgress: CGFloat? {
        displayLink == nil ? nil : targetProgress
    }

    func start(
        from startProgress: CGFloat,
        to targetProgress: CGFloat,
        forWindowResize: Bool,
        onProgress: @escaping (CGFloat) -> Void,
        onCompletion: @escaping () -> Void
    ) {
        stop()
        isWindowResize = forWindowResize
        self.startProgress = startProgress
        self.targetProgress = targetProgress
        self.onProgress = onProgress
        self.onCompletion = onCompletion
        startedAt = forWindowResize ? nil : CACurrentMediaTime()

        let link = CADisplayLink(
            target: self,
            selector: #selector(displayLinkDidFire(_:))
        )
        if forWindowResize {
            link.preferredFrameRateRange = CAFrameRateRange(minimum: 30, maximum: 60, preferred: 60)
        } else if UIScreen.main.maximumFramesPerSecond >= 120 {
            link.preferredFrameRateRange = CAFrameRateRange(
                minimum: 80,
                maximum: 120,
                preferred: 120
            )
        }
        displayLink = link
        link.add(to: .main, forMode: .common)
    }

    func stop() {
        displayLink?.invalidate()
        displayLink = nil
        startedAt = nil
        onProgress = nil
        onCompletion = nil
    }

    @objc private func displayLinkDidFire(_ displayLink: CADisplayLink) {
        // A window resize can spend its first frame performing system layout.
        // Start this short transition when the display can present its first sample.
        let startTime = startedAt ?? displayLink.targetTimestamp
        if startedAt == nil { startedAt = startTime }
        let elapsed = max(displayLink.targetTimestamp - startTime, 0)
        let duration = isWindowResize ? 0.26 : settleDuration
        guard elapsed < duration else {
            let completion = onCompletion
            onProgress?(targetProgress)
            stop()
            completion?()
            return
        }

        let distance = targetProgress - startProgress
        let sampledProgress: CGFloat
        if isWindowResize {
            let t = CGFloat(elapsed / duration)
            sampledProgress = startProgress + distance * t * t * (3 - 2 * t)
        } else {
            sampledProgress = startProgress + spring.value(target: distance, initialVelocity: CGFloat.zero, time: elapsed)
        }
        onProgress?(min(max(sampledProgress, 0), 1))
    }
}

#if DEBUG || TOP_EDGE_DIAGNOSTICS
@MainActor
private final class DrawerFrameTraceSession {
    let sequence: Int
    private let startProgress: Double
    private let logicalStartProgress: Double
    private let beganAt: CFTimeInterval
    private let maximumFramesPerSecond: Int
    private let displayLinkTarget: DrawerFrameDisplayLinkTarget
    private var displayLink: CADisplayLink?
    private var previousTimestamp: CFTimeInterval?
    private var previousExpectedInterval: CFTimeInterval?
    private var touchSampleCount: Int?
    private var finalProgress: Double?
    private var samples: [DrawerFrameTraceSample] = []

    init(sequence: Int, startProgress: CGFloat, logicalStartProgress: CGFloat) {
        self.sequence = sequence
        self.startProgress = Double(startProgress)
        self.logicalStartProgress = Double(logicalStartProgress)
        beganAt = CACurrentMediaTime()
        maximumFramesPerSecond = UIScreen.main.maximumFramesPerSecond
        displayLinkTarget = DrawerFrameDisplayLinkTarget()
        samples.reserveCapacity(256)

        displayLinkTarget.session = self
        let displayLink = CADisplayLink(
            target: displayLinkTarget,
            selector: #selector(DrawerFrameDisplayLinkTarget.displayLinkDidFire(_:))
        )
        if maximumFramesPerSecond >= 120 {
            displayLink.preferredFrameRateRange = CAFrameRateRange(
                minimum: 80,
                maximum: 120,
                preferred: 120
            )
        }
        self.displayLink = displayLink
        displayLink.add(to: .main, forMode: .common)
    }

    func displayLinkDidFire(_ displayLink: CADisplayLink) {
        if let previousTimestamp,
           let previousExpectedInterval,
           previousExpectedInterval > 0 {
            let interval = displayLink.timestamp - previousTimestamp
            if interval > 0 {
                samples.append(
                    DrawerFrameTraceSample(
                        interval: interval,
                        expectedInterval: previousExpectedInterval,
                        headroom: displayLink.targetTimestamp - CACurrentMediaTime()
                    )
                )
            }
        }
        previousTimestamp = displayLink.timestamp
        let nextExpectedInterval = displayLink.targetTimestamp - displayLink.timestamp
        previousExpectedInterval = nextExpectedInterval > 0
            ? nextExpectedInterval
            : displayLink.duration
    }

    func markTouchEnded(finalProgress: CGFloat?) {
        touchSampleCount = samples.count
        self.finalProgress = finalProgress.map(Double.init)
    }

    func stop(reason: String) -> DrawerFrameTraceSnapshot {
        displayLink?.invalidate()
        displayLink = nil
        displayLinkTarget.session = nil
        return DrawerFrameTraceSnapshot(
            sequence: sequence,
            reason: reason,
            startProgress: startProgress,
            logicalStartProgress: logicalStartProgress,
            finalProgress: finalProgress,
            duration: max(CACurrentMediaTime() - beganAt, 0),
            maximumFramesPerSecond: maximumFramesPerSecond,
            touchSampleCount: touchSampleCount ?? samples.count,
            samples: samples
        )
    }
}

@MainActor
private enum DrawerFrameTrace {
    #if DEBUG || TOP_EDGE_DIAGNOSTICS
    private static let enabled = ProcessInfo.processInfo.arguments.contains("-diagnoseDrawerFrames")
    #else
    private static let enabled = false
    #endif
    private static var sequence = 0
    private static var activeSession: DrawerFrameTraceSession?
    private static var timeoutTask: Task<Void, Never>?
    private static var settleCompletionTask: Task<Void, Never>?

    static func begin(startProgress: CGFloat, logicalStartProgress: CGFloat) {
        guard enabled else { return }
        finish(reason: "interrupted")
        sequence &+= 1
        activeSession = DrawerFrameTraceSession(
            sequence: sequence,
            startProgress: startProgress,
            logicalStartProgress: logicalStartProgress
        )
        let expectedSequence = sequence
        timeoutTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(8))
            guard !Task.isCancelled,
                  activeSession?.sequence == expectedSequence else { return }
            finish(reason: "timeout")
        }
    }

    static func touchEnded(finalProgress: CGFloat?) {
        guard enabled, let activeSession else { return }
        activeSession.markTouchEnded(finalProgress: finalProgress)
        timeoutTask?.cancel()
        timeoutTask = nil
        settleCompletionTask?.cancel()
        let expectedSequence = activeSession.sequence
        settleCompletionTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(700))
            guard !Task.isCancelled,
                  DrawerFrameTrace.activeSession?.sequence == expectedSequence else { return }
            finish(reason: "settle_complete")
        }
    }

    static func rootDidDisappear() {
        guard enabled else { return }
        finish(reason: "root_disappear")
    }

    static func sceneDidDeactivate() {
        guard enabled else { return }
        finish(reason: "scene_deactivate")
    }

    private static func finish(reason: String) {
        guard let activeSession else { return }
        timeoutTask?.cancel()
        timeoutTask = nil
        settleCompletionTask?.cancel()
        settleCompletionTask = nil
        self.activeSession = nil
        let snapshot = activeSession.stop(reason: reason)
        Task.detached(priority: .utility) {
            DrawerFrameTraceFormatter.emit(snapshot)
        }
    }
}

#else
@MainActor
private enum DrawerFrameTrace {
    static func begin(startProgress: CGFloat, logicalStartProgress: CGFloat) {}
    static func touchEnded(finalProgress: CGFloat?) {}
    static func rootDidDisappear() {}
    static func sceneDidDeactivate() {}
}
#endif

private struct ConversationPositionRequestKey: Hashable {
    let conversationID: UUID
    let request: Int
}

// Commands and measured-row acknowledgements belong to both the current
// return request and row set; a previous publication cannot complete them.
private struct ConversationBottomAnchorID: Hashable {
    let positionRequest: ConversationPositionRequestKey
    let messageIDs: [UUID]
}

// Stable message identity shared by native cells and message callbacks.
private enum ConversationMessageHostID: Hashable {
    case message(UUID)
}

private struct ConversationMessageHost: Identifiable {
    let id: ConversationMessageHostID
    let index: Int
    let message: ChatMessage
    let citationSources: [MessageCitationSource]
    let isSendPresentationReservation: Bool
    let continuesUserBatch: Bool
    let hasFollowingUserBatch: Bool
}

private let chatSendPlacementDuration: TimeInterval = 0.32

// Commands address only the current native transcript. Cancellation is a
// failed landing; callers must not release presentation gates on that result.
@MainActor
private struct ChatTranscriptProxy {
    let native: NativeChatScrollDriver

    private func nativeTarget<ID: Hashable>(_ id: ID, anchor: UnitPoint?) -> NativeChatScrollTarget? {
        if let host = id as? ConversationMessageHostID,
           case let .message(messageID) = host { return .row(messageID, anchor ?? .center) }
        if let messageID = id as? UUID { return .row(messageID, anchor ?? .center) }
        if let bottom = id as? ConversationBottomAnchorID {
            guard (native.latestGeometry?.publicationID.base as? NativeChatPublicationID)?.anchorID == bottom else {
                #if DEBUG
                ChatBottomTrace.log("NATIVE_TARGET_REJECT reason=publicationNotCurrent"
                    + " expectedRows=\(bottom.messageIDs.count)"
                    + " currentRows=\((native.latestGeometry?.publicationID.base as? NativeChatPublicationID)?.anchorID.messageIDs.count ?? -1)")
                #endif
                return nil
            }
            return .bottom
        }
        return nil
    }

    func animate<ID: Hashable>(_ id: ID, anchor: UnitPoint, duration: TimeInterval,
                              timing: NativeChatScrollTiming = .smooth) async -> Bool {
        guard let target = nativeTarget(id, anchor: anchor) else { return false }
        return await native.scrollAndWait(to: target, duration: duration, timing: timing)
    }

    /// Navigation updates the real UIScrollView viewport, so cells follow it
    /// throughout the move. Edge buttons may opt into distance-aware timing.
    func navigate<ID: Hashable>(_ id: ID, anchor: UnitPoint,
                               timing: NativeChatScrollTiming = .system) async -> Bool {
        guard let target = nativeTarget(id, anchor: anchor) else { return false }
        return await native.scrollAndWait(to: target, timing: timing)
    }
}

private struct NativeChatPublicationID: Hashable {
    let anchorID: ConversationBottomAnchorID
    let layoutRequestID: UUID?
}

/// Only inputs used by hosted message layout/appearance; unrelated settings and
/// the conversation's streaming revision do not invalidate every row.
private struct NativeChatPresentationRevision: Hashable {
    let localeIdentifier: String
    let isDark: Bool
    let dynamicTypeSize: DynamicTypeSize
    let layoutDirection: LayoutDirection
    let themePaletteID: ThemePaletteID
    let customThemeColorARGB: Int
    let chatBackgroundMaskStrength: Double
    let showTokenUsage: Bool
    let chatFontScale: Double
    let messageActionSizePercent: Int
    let chatBubbleSpacing: Double
    let assistantMessageLineSpacing: Double
    let assistantMarkdownListItemSpacing: Double
    let assistantMarkdownBlockSpacingScale: Double
    let appFontPostScriptName: String?
    let userBubbleSendAnimationStyle: UserBubbleSendAnimationStyle
    let showUserAvatar: Bool
    let showUserName: Bool
    let showUserTimestamp: Bool
    let showModelIcon: Bool
    let showModelName: Bool
    let showModelTimestamp: Bool
    let showProviderInChatMessage: Bool
    let aiMessageReactionsEnabled: Bool
    let assistantMessageActionOrder: [AssistantMessageInlineAction]
    let hiddenAssistantMessageActions: Set<AssistantMessageInlineAction>
    let enableUserMarkdown: Bool
    let enableReasoningMarkdown: Bool
    let enableAssistantMarkdown: Bool
    let aiTextColorsEnabled: Bool
    let htmlRunnerEnabled: Bool
    let htmlRunnerAllowCurrentChat: Bool
    let autoCollapseCodeBlock: Bool
    let autoCollapseCodeBlockLines: Int
    let codeBlockAppearance: CodeBlockAppearance
    let autoCollapseThinking: Bool
    let fullyCollapseThinking: Bool
    let userChatBubbleStyle: ChatBubbleStyle
    let assistantChatBubbleStyle: ChatBubbleStyle
    let thinkingChatBubbleStyle: ChatBubbleStyle
    let userChatBubbleColorARGB: Int?
    let assistantChatBubbleColorARGB: Int?
    let thinkingChatBubbleColorARGB: Int?
    let userChatTextColorARGB: Int?
    let assistantChatTextColorARGB: Int?
    let thinkingChatTextColorARGB: Int?
    let assistantLargeHeadingColorARGB: Int?
    let assistantSmallHeadingColorARGB: Int?
    let userChatBubbleOpacity: Double
    let assistantChatBubbleOpacity: Double
    let thinkingChatBubbleOpacity: Double
    let liquidGlassBubbleOpacity: Double
    let appleGlassBubbleOpacity: Double
    let thinkingBubbleTitle: String
    let chatSegmentedReply: Bool
    let replySegmentLimit: Int
    let groupChatForceAssistantBubble: Bool
    let groupChatBubbleOpacity: Double
    let groupChatBubbleStyle: ChatBubbleStyle
    let groupAssistantBubbleColors: [String: Int]

    init(preferences: UserPreferences, locale: Locale, colorScheme: ColorScheme,
         dynamicTypeSize: DynamicTypeSize, layoutDirection: LayoutDirection) {
        localeIdentifier = locale.identifier
        isDark = colorScheme == .dark
        self.dynamicTypeSize = dynamicTypeSize
        self.layoutDirection = layoutDirection
        themePaletteID = preferences.themePaletteID
        customThemeColorARGB = preferences.customThemeColorARGB
        chatBackgroundMaskStrength = preferences.chatBackgroundMaskStrength
        showTokenUsage = preferences.showTokenUsage
        chatFontScale = preferences.chatFontScale
        messageActionSizePercent = preferences.messageActionSizePercent
        chatBubbleSpacing = preferences.effectiveChatBubbleSpacing
        assistantMessageLineSpacing = preferences.assistantMessageLineSpacing
        assistantMarkdownListItemSpacing = preferences.assistantMarkdownListItemSpacing
        assistantMarkdownBlockSpacingScale = preferences.assistantMarkdownBlockSpacingScale
        appFontPostScriptName = preferences.appFontPostScriptName
        userBubbleSendAnimationStyle = preferences.userBubbleSendAnimationStyle
        showUserAvatar = preferences.showUserAvatar
        showUserName = preferences.showUserName
        showUserTimestamp = preferences.showUserTimestamp
        showModelIcon = preferences.showModelIcon
        showModelName = preferences.showModelName
        showModelTimestamp = preferences.showModelTimestamp
        showProviderInChatMessage = preferences.showProviderInChatMessage
        aiMessageReactionsEnabled = preferences.aiMessageReactionsEnabled
        assistantMessageActionOrder = preferences.assistantMessageActionOrder
        hiddenAssistantMessageActions = preferences.hiddenAssistantMessageActions
        enableUserMarkdown = preferences.enableUserMarkdown
        enableReasoningMarkdown = preferences.enableReasoningMarkdown
        enableAssistantMarkdown = preferences.enableAssistantMarkdown
        aiTextColorsEnabled = preferences.aiTextColorsEnabled
        htmlRunnerEnabled = preferences.htmlRunnerEnabled
        htmlRunnerAllowCurrentChat = preferences.htmlRunnerAllowCurrentChat
        autoCollapseCodeBlock = preferences.autoCollapseCodeBlock
        autoCollapseCodeBlockLines = preferences.autoCollapseCodeBlockLines
        codeBlockAppearance = preferences.codeBlockAppearance
        autoCollapseThinking = preferences.autoCollapseThinking
        fullyCollapseThinking = preferences.fullyCollapseThinking
        userChatBubbleStyle = preferences.userChatBubbleStyle
        assistantChatBubbleStyle = preferences.assistantChatBubbleStyle
        thinkingChatBubbleStyle = preferences.thinkingChatBubbleStyle
        userChatBubbleColorARGB = preferences.userChatBubbleColorARGB
        assistantChatBubbleColorARGB = preferences.assistantChatBubbleColorARGB
        thinkingChatBubbleColorARGB = preferences.thinkingChatBubbleColorARGB
        userChatTextColorARGB = preferences.userChatTextColorARGB
        assistantChatTextColorARGB = preferences.assistantChatTextColorARGB
        thinkingChatTextColorARGB = preferences.thinkingChatTextColorARGB
        assistantLargeHeadingColorARGB = preferences.assistantLargeHeadingColorARGB
        assistantSmallHeadingColorARGB = preferences.assistantSmallHeadingColorARGB
        userChatBubbleOpacity = preferences.userChatBubbleOpacity
        assistantChatBubbleOpacity = preferences.assistantChatBubbleOpacity
        thinkingChatBubbleOpacity = preferences.thinkingChatBubbleOpacity
        liquidGlassBubbleOpacity = preferences.liquidGlassBubbleOpacity
        appleGlassBubbleOpacity = preferences.appleGlassBubbleOpacity
        thinkingBubbleTitle = preferences.thinkingBubbleTitle
        chatSegmentedReply = preferences.chatSegmentedReply
        replySegmentLimit = preferences.replySegmentLimit
        groupChatForceAssistantBubble = preferences.groupChatForceAssistantBubble
        groupChatBubbleOpacity = preferences.groupChatBubbleOpacity
        groupChatBubbleStyle = preferences.groupChatBubbleStyle
        groupAssistantBubbleColors = preferences.groupAssistantBubbleColors
    }
}

/// Non-observable storage: compare the complete presentation value once per
/// transcript update, then share an exact change token across all row keys.
@MainActor
private final class NativeChatPresentationCache {
    private var value: NativeChatPresentationRevision?
    private var revision = UUID()
    func token(for value: NativeChatPresentationRevision) -> UUID {
        if self.value != value {
            self.value = value
            revision = UUID()
        }
        return revision
    }
}

private struct NativeChatAuxiliaryRevision: Hashable {
    let showsDivider: Bool
    let isCompression: Bool
    let isCompressing: Bool
    let presentation: UUID
}

private struct NativeChatRowRevision: Hashable {
    let selectionSession: UUID?
    let presentation: UUID
    let message: ChatMessage
    let citations: [MessageCitationSource]
    let isReservation: Bool
    let continuesUserBatch: Bool
    let hasFollowingUserBatch: Bool
    let isConversationTail: Bool
    let hasDivider: Bool
    let isCompression: Bool
    let layoutRequestID: UUID?
    let sendAnimationRequestID: UUID?
    let sendAnimationEnabled: Bool
    let isGroupConversation: Bool
    let isDark: Bool
}

@Observable @MainActor
private final class NativeTranscriptGeometryRelay {
    var geometry: NativeChatScrollGeometry?
    var codeFrames: [UUID: CGRect] = [:]
    var acceptedMessageFrames: [UUID: CGRect] = [:]
}

/// This small leaf observes native geometry; a pan does not rebuild every
/// hosted message just to transfer the current visible frames.
private struct NativeTranscriptPreferences: View {
    let relay: NativeTranscriptGeometryRelay
    let publicationID: NativeChatPublicationID

    var body: some View {
        let geometry = relay.geometry.flatMap {
            $0.publicationID == AnyHashable(publicationID) ? $0 : nil
        }
        Color.clear
            .frame(width: 0, height: 0)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            .preference(
                key: MessageFramePreferenceKey.self,
                value: geometry.map {
                    ConversationMessageFrameSnapshot(
                        anchorID: publicationID.anchorID,
                        frames: $0.frames,
                        layoutRequestID: publicationID.layoutRequestID
                    )
                }
            )
            .preference(
                key: ConversationBottomAnchorFramePreferenceKey.self,
                value: geometry.map {
                    ConversationBottomAnchorFrame(
                        anchorID: publicationID.anchorID,
                        frame: $0.bottomSpacerFrame,
                        layoutRequestID: publicationID.layoutRequestID
                    )
                }
            )
            .preference(key: CodeDisclosureLayoutPreferenceKey.self, value: relay.codeFrames)
    }
}

private struct PendingKeyboardViewportPin: Equatable {
    let anchorID: ConversationBottomAnchorID
    let generation: Int
    let preKeyboardBottomOffsetY: CGFloat?
    let allowsViewportTransitionCommit: Bool

    var positionRequest: ConversationPositionRequestKey {
        anchorID.positionRequest
    }
}

// An exact staged send whose concrete user row appeared while the software
// keyboard was still dismissing. The assistant identity is retained after the
// visual gate opens so keyboard dismissal and the final tail can share one
// trajectory without weakening the ordinary send fallback.
private struct KeyboardUnifiedSendHandoff: Equatable {
    let requestID: UUID
    let conversationID: UUID
    let userMessageID: UUID
    let assistantMessageID: UUID
}

private struct ConversationBottomAnchorFrame: Equatable {
    let anchorID: ConversationBottomAnchorID
    let frame: CGRect
    var layoutRequestID: UUID? = nil

    var positionRequest: ConversationPositionRequestKey {
        anchorID.positionRequest
    }
}

// A reasoning finish is identified only by stable transcript identity. In
// particular, message.updatedAt is deliberately absent: ordinary streaming
// batches keep mutating it after the automatic collapse has begun.
private struct AutomaticReasoningCollapseObservation: Equatable {
    let anchorID: ConversationBottomAnchorID
    let tailMessageID: UUID
    let segmentID: UUID
    let finishedAt: Date?
    let messageUpdatedAt: Date
    let isStreaming: Bool
    let autoCollapseEnabled: Bool
    let isExpanded: Bool
    let hasVisibleText: Bool

    static func == (
        lhs: AutomaticReasoningCollapseObservation,
        rhs: AutomaticReasoningCollapseObservation
    ) -> Bool {
        // updatedAt is carried only as finish provenance. Excluding it from
        // equality keeps ordinary streaming batches from invoking this
        // synchronous transition reducer on every body update.
        lhs.anchorID == rhs.anchorID
            && lhs.tailMessageID == rhs.tailMessageID
            && lhs.segmentID == rhs.segmentID
            && lhs.finishedAt == rhs.finishedAt
            && lhs.isStreaming == rhs.isStreaming
            && lhs.autoCollapseEnabled == rhs.autoCollapseEnabled
            && lhs.isExpanded == rhs.isExpanded
            && lhs.hasVisibleText == rhs.hasVisibleText
    }
}

private struct AutomaticReasoningCollapseIdentity: Equatable {
    let anchorID: ConversationBottomAnchorID
    let tailMessageID: UUID
    let segmentID: UUID
    let finishedAt: Date
}

// ReasoningCard owns its temporary streaming disclosure state locally. Mirror
// only the stable transcript key at the scroll root so a manual collapse can
// suppress the automatic-finish reducer without coupling layout to that view.
private struct ManualStreamingReasoningCollapseKey: Equatable {
    let anchorID: ConversationBottomAnchorID
    let tailMessageID: UUID
    let segmentID: UUID
}

// MessageFramePreferenceKey can publish an empty frame table immediately
// before the model's expanded -> collapsed onChange. Keep the last concrete,
// visible expanded tail outside that mutable table so admission still has the
// pre-collapse geometry proven by the previous layout generation.
private struct AutomaticReasoningExpandedCheckpoint: Equatable {
    let anchorID: ConversationBottomAnchorID
    let tailMessageID: UUID
    let segmentID: UUID
    let frameGeneration: UInt64
    let frame: CGRect
    let scrollViewIdentity: ObjectIdentifier
    let contentHeight: CGFloat
    let contentOffsetY: CGFloat
    let minimumOffsetY: CGFloat
    let adjustedContentInsetBottom: CGFloat
}

private struct AutomaticReasoningCollapseAuthorization: Equatable {
    let identity: AutomaticReasoningCollapseIdentity
    let checkpoint: AutomaticReasoningExpandedCheckpoint
}

private struct AutomaticReasoningCollapseGeometryChange {
    let anchorID: ConversationBottomAnchorID
    let previousContentHeight: CGFloat
    let contentHeight: CGFloat
    let previousContainerHeight: CGFloat
    let containerHeight: CGFloat
    let signedDistanceFromBottom: CGFloat
    let previousWasAtBottom: Bool
    let positionWasUserOwned: Bool
}

private struct AutomaticReasoningCollapseOwnerID: Equatable {
    let anchorID: ConversationBottomAnchorID
    let generation: UInt64
}

private struct AutomaticReasoningCollapseRearmRequest: Equatable {
    let ownerID: AutomaticReasoningCollapseOwnerID
    let attempt: UInt8
}

// One owner performs one physical write. Once a newer concrete collapsed tail
// is visible it emits its own typed semantic-bottom rearm and remains alive
// until UIKit subsequently acknowledges exact bottom.
private struct AutomaticReasoningCollapseOwner: Equatable {
    let id: AutomaticReasoningCollapseOwnerID
    let identity: AutomaticReasoningCollapseIdentity
    let checkpoint: AutomaticReasoningExpandedCheckpoint
    let appliedOffsetY: CGFloat
    var didRequestBottomRearm: Bool
    var didAcknowledgeBottomRearm: Bool
    var bottomRearmAttempt: UInt8
}

private enum AutomaticReasoningCollapseGeometryDisposition {
    case unowned
    case pendingCollapseSample
    case consumedUnowned
    case owned(AutomaticReasoningCollapseOwnerID)
}

private struct ConversationMessageFrameSnapshot: Equatable {
    let anchorID: ConversationBottomAnchorID
    var frames: [UUID: CGRect]
    var layoutRequestID: UUID? = nil
}

private struct OffscreenStreamingDisplayCandidate: Equatable {
    let conversationID: UUID
    let messageID: UUID
}

/// Reference-backed so lease bookkeeping never becomes a SwiftUI invalidation
/// source for the long transcript. All mutations originate from main-view
/// callbacks and remain serialized with AppModel's MainActor stream updates.
private final class OffscreenStreamingDisplayState {
    var candidate: OffscreenStreamingDisplayCandidate?
    var didUserDetachFromTail = false
}

private enum MessageNavigationAction: Equatable {
    case top
    case previousUserMessage
    case nextUserMessage
    case message(UUID)
    case bottom
}

private struct MessageNavigationRequest: Equatable {
    let sequence: Int
    let positionRequest: ConversationPositionRequestKey
    let action: MessageNavigationAction
}

// An explicit edge navigation first releases any retained iOS 18 semantic
// `.bottom` position while preserving the visible offset. The source anchor is
// part of the identity so an acknowledgement from an older transcript
// revision can never start a newer window mutation.
private struct EdgeNavigationNativeReleaseID: Equatable {
    let sequence: Int
    let positionRequest: ConversationPositionRequestKey
    let sourceAnchorID: ConversationBottomAnchorID
}

// Ordinary send positioning uses the same release principle, independently
// from the accepted keyboard-unified handoff. The request UUID and the exact
// user-only projection revision form the complete token.
private struct SendPositionNativeReleaseID: Equatable {
    let requestID: UUID
    let sourceAnchorID: ConversationBottomAnchorID
}

// Model edits and code disclosure share release, concrete layout and landing.
// The typed edit prevents a display-only disclosure from entering deletion.
private enum MessageViewportEdit {
    case deletion(ChatMessage, allVersions: Bool)
    case replacement(ChatMessage, with: ChatMessage)
    case codeDisclosure(ChatMessage, change: CodeDisclosureChange, anchorY: CGFloat)

    var message: ChatMessage {
        switch self {
        case .deletion(let message, _), .replacement(let message, _),
             .codeDisclosure(let message, _, _): return message
        }
    }

    var replacementMessage: ChatMessage? {
        if case .replacement(_, let message) = self { return message }
        return nil
    }

    var codeDisclosure: CodeDisclosureChange? {
        if case .codeDisclosure(_, let change, _) = self { return change }
        return nil
    }
}

private struct MessageReplacementViewportRequest {
    let id: UUID
    let edit: MessageViewportEdit
    var message: ChatMessage { edit.message }
    var replacementMessage: ChatMessage? { edit.replacementMessage }
    var codeDisclosure: CodeDisclosureChange? { edit.codeDisclosure }
    let sourceAnchorID: ConversationBottomAnchorID
    let scrollViewIdentity: ObjectIdentifier
    let readingAnchorID: UUID?
    let readingAnchorMinY: CGFloat?
    let precedingUserID: UUID?
    let sourceWasAutoFollowEngaged: Bool
    let sourceWasAtBottom: Bool
    var codeLayoutSize: CGSize?
    // Text cadence can pause, but completion/reasoning/tool updates still land
    // in the model. Hold one display value only for this existing handoff.
    var streamingMessage: ChatMessage?
    var readingAnchorMaxY: CGFloat?
    var keepsExactBottom = false
    var deletionReadingFraction: CGFloat?
    var usesNativeLanding: Bool {
        replacementMessage != nil || codeDisclosure != nil || keepsExactBottom || deletionReadingFraction != nil
    }
    var didCommit = false
    var landingAnchorID: ConversationBottomAnchorID?
    var targetMessageID: UUID?
    // One real native reveal can admit an offscreen replacement target. Its
    // measured geometry still owns the subsequent exact edge correction.
    var didRequestTargetReveal = false
    var didIssueLanding = false
    var layoutWaitReason: String?
}

// Pure selection policy shared by the real deletion path and offline tests.
private enum MessageDeletionLandingPolicy {
    static func targetID(
        deletedID: UUID,
        readingAnchorID: UUID?,
        precedingUserID: UUID?,
        sourceIDs: [UUID],
        survivingIDs: [UUID]
    ) -> UUID? {
        let survivors = Set(survivingIDs)
        if let readingAnchorID, survivors.contains(readingAnchorID) {
            return readingAnchorID
        }
        if let precedingUserID, survivors.contains(precedingUserID) {
            return precedingUserID
        }
        if let index = sourceIDs.firstIndex(of: deletedID) {
            if let next = sourceIDs.dropFirst(index + 1).first(where: survivors.contains) {
                return next
            }
            if let previous = sourceIDs.prefix(index).last(where: survivors.contains) {
                return previous
            }
        }
        return survivingIDs.first
    }
}

private struct MessageTargetLandingSnapshot {
    let scrollViewIdentity: ObjectIdentifier
    let targetFrame: CGRect
    let contentSize: CGSize
    let viewportSize: CGSize
    let contentOffset: CGPoint
    let insetTop: CGFloat
    let insetBottom: CGFloat

    var isFinite: Bool {
        targetFrame.minX.isFinite
            && targetFrame.minY.isFinite
            && targetFrame.width.isFinite
            && targetFrame.height.isFinite
            && contentSize.width.isFinite
            && contentSize.height.isFinite
            && viewportSize.width.isFinite
            && viewportSize.height.isFinite
            && contentOffset.x.isFinite
            && contentOffset.y.isFinite
            && insetTop.isFinite
            && insetBottom.isFinite
    }

    func isStable(comparedTo other: Self, tolerance: CGFloat = 0.75) -> Bool {
        scrollViewIdentity == other.scrollViewIdentity
            && Self.isNear(targetFrame.minX, other.targetFrame.minX, tolerance: tolerance)
            && Self.isNear(targetFrame.minY, other.targetFrame.minY, tolerance: tolerance)
            && Self.isNear(targetFrame.width, other.targetFrame.width, tolerance: tolerance)
            && Self.isNear(targetFrame.height, other.targetFrame.height, tolerance: tolerance)
            && Self.isNear(contentSize.width, other.contentSize.width, tolerance: tolerance)
            && Self.isNear(contentSize.height, other.contentSize.height, tolerance: tolerance)
            && Self.isNear(viewportSize.width, other.viewportSize.width, tolerance: tolerance)
            && Self.isNear(viewportSize.height, other.viewportSize.height, tolerance: tolerance)
            && Self.isNear(contentOffset.x, other.contentOffset.x, tolerance: tolerance)
            && Self.isNear(contentOffset.y, other.contentOffset.y, tolerance: tolerance)
            && Self.isNear(insetTop, other.insetTop, tolerance: tolerance)
            && Self.isNear(insetBottom, other.insetBottom, tolerance: tolerance)
    }

    private static func isNear(
        _ lhs: CGFloat,
        _ rhs: CGFloat,
        tolerance: CGFloat
    ) -> Bool {
        abs(lhs - rhs) <= tolerance
    }
}

@MainActor
private final class WeakChatScrollViewBox {
    weak var registration: ChatScrollViewRegistration?

    var scrollView: UIScrollView? { registration?.scrollView }
}

/// Reads the composer's system motion at keyboard notifications/layout only.
/// Keeps weak owners and scalar animation identity, without polling, retaining
/// animations, or searching through messages.
@MainActor
private final class ComposerKeyboardMotionSource {
    weak var inputView: ComposerInputTextView?
    private(set) var animationDuration: TimeInterval = 0.383
    private(set) var animationCurve = 7

    private struct OpeningFrame {
        weak var scrollView: UIScrollView?
        let conversationID: UUID
        let begin: CGRect?
        let frame: CGRect
    }
    private var deferredOpeningFrame: OpeningFrame?
    private struct TranslationMotion {
        let opening: OpeningFrame?
        weak var input: ComposerInputTextView?
        weak var window: UIWindow?
        weak var layer: CALayer?
        let identity: ComposerInputIdentity
        let key: String
        let keyPath: String
        let from: CGPoint
        let to: CGPoint
        let duration: TimeInterval
        let beginTime: CFTimeInterval
    }
    private var translationMotions: [TranslationMotion] = []

    /// A late geometry correction must not start another text lift after the
    /// editor has reached its actual displayed destination. Read only during
    /// an already-owned retarget; first keyboard transitions keep their motion.
    func inputPositionIsSettled(in scrollView: UIScrollView,
                                conversationID: UUID) -> Bool {
        guard let inputView, inputView.identity.conversationID == conversationID,
              let window = inputView.window, window === scrollView.window,
              let shown = inputView.layer.presentation(),
              let shownWindow = window.layer.presentation() else { return false }
        let modelPoint = inputView.layer.convert(inputView.layer.bounds.origin, to: window.layer)
        let shownPoint = shown.convert(shown.bounds.origin, to: shownWindow)
        guard modelPoint.y.isFinite, shownPoint.y.isFinite else { return false }
        if abs(modelPoint.y - shownPoint.y) <= 0.5 { return true }
        // A nonanimated height/layout write can precede the next display
        // commit. Its stale presentation value is not an ongoing transition.
        var ancestor: UIView? = inputView
        while let view = ancestor, view !== window {
            if (view.layer.animationKeys() ?? []).contains(where: { key in
                guard let motion = view.layer.animation(forKey: key) as? CAPropertyAnimation else {
                    return false
                }
                return motion.keyPath == "position" || motion.keyPath == "bounds.origin"
            }) { return false }
            ancestor = view.superview
        }
        return true
    }

    func viewportAnimationDuration(synchronousLayout: Bool) -> TimeInterval {
        // UIKit can resize the transcript before our keyboard notification
        // observer runs. The current animation then owns this layout, even
        // when the previous input-mode/foreground notification had duration 0.
        let inherited = UIView.inheritedAnimationDuration
        if synchronousLayout, UIView.areAnimationsEnabled,
           inherited.isFinite, inherited > 0 {
            return inherited
        }
        return animationDuration
    }

    /// UIKit can already have animated the legal-offset clamp during a
    /// keyboard resize. Adopt that motion together with its scroll-edge
    /// compensation instead of rewinding just the scroll view's layer.
    func inheritedViewportDuration(in scrollView: UIScrollView,
                                   conversationID: UUID, targetY: CGFloat,
                                   requiresKeyboardTimingMatch: Bool) -> TimeInterval? {
        guard abs(scrollView.contentOffset.y - targetY) <= 0.5,
              let inputView, inputView.identity.conversationID == conversationID,
              let window = inputView.window, window === scrollView.window else { return nil }
        let offsetMotions = (scrollView.layer.animationKeys() ?? []).compactMap {
            scrollView.layer.animation(forKey: $0) as? CABasicAnimation
        }.filter { $0.keyPath == "bounds.origin" }
        if !requiresKeyboardTimingMatch {
            // UIKit is already moving to this exact bottom offset. Preserve
            // that complete motion instead of discarding only its scroll half
            // because the keyboard's separately installed clock differs.
            let now = scrollView.layer.convertTime(CACurrentMediaTime(), from: nil)
            let remaining = offsetMotions.compactMap { motion -> TimeInterval? in
                guard motion.isAdditive, !motion.autoreverses, motion.repeatCount == 0,
                      motion.duration.isFinite, motion.duration > 0,
                      motion.beginTime.isFinite, motion.speed == 1,
                      let from = (motion.fromValue as? NSValue)?.cgPointValue,
                      let to = (motion.toValue as? NSValue)?.cgPointValue,
                      from.y.isFinite, abs(from.y) > 0.5, abs(from.x) <= 0.5,
                      abs(to.x) <= 0.5, abs(to.y) <= 0.5 else { return nil }
                let elapsed = motion.beginTime == 0 ? 0 : now - motion.beginTime
                let remaining = motion.duration - elapsed
                return remaining.isFinite && remaining > 0 ? remaining : nil
            }.max()
            return remaining
        }
        // Send placement keeps its original, stricter keyboard handoff.
        let motions = offsetMotions.compactMap { $0 as? CASpringAnimation }
        guard motions.count == 1, let motion = motions.first,
              motion.isAdditive, motion.duration.isFinite, motion.duration > 0,
              let from = (motion.fromValue as? NSValue)?.cgPointValue,
              let to = (motion.toValue as? NSValue)?.cgPointValue,
              from.y.isFinite, abs(from.y) > 0.5, abs(from.x) <= 0.5,
              abs(to.x) <= 0.5, abs(to.y) <= 0.5 else { return nil }
        let elapsed = motion.beginTime == 0 ? 0
            : scrollView.layer.convertTime(CACurrentMediaTime(), from: nil) - motion.beginTime
        guard elapsed >= 0, elapsed < motion.duration else { return nil }
        var ancestor: UIView? = inputView
        while let view = ancestor, view !== window {
            for key in view.layer.animationKeys() ?? [] {
                guard let source = view.layer.animation(forKey: key) as? CASpringAnimation,
                      source.keyPath == "position" || source.keyPath == "bounds.origin",
                      source.isAdditive,
                      let sourceFrom = (source.fromValue as? NSValue)?.cgPointValue,
                      // A bounds-origin delta translates descendants in the
                      // opposite direction to an equal position delta.
                      (source.keyPath == "bounds.origin" ? -sourceFrom.y : sourceFrom.y) * from.y < 0,
                      abs(source.duration - motion.duration) <= 0.001,
                      abs(source.mass - motion.mass) <= 0.001,
                      abs(source.stiffness - motion.stiffness) <= 0.001,
                      abs(source.damping - motion.damping) <= 0.001,
                      abs(source.initialVelocity - motion.initialVelocity) <= 0.001 else { continue }
                let sourceBegin = source.beginTime == 0 ? 0
                    : scrollView.layer.convertTime(source.beginTime, from: view.layer)
                guard abs(sourceBegin - motion.beginTime) <= 0.001 else { continue }
                return motion.duration - elapsed
            }
            ancestor = view.superview
        }
        return nil
    }

    func clearDeferredOpening(in scrollView: UIScrollView) {
        if deferredOpeningFrame?.scrollView === scrollView { deferredOpeningFrame = nil }
    }

    private func matchesFrame(_ a: CGRect, _ b: CGRect) -> Bool {
        a.minX == b.minX && a.width == b.width
            && abs(a.minY - b.minY) <= 0.5 && abs(a.maxY - b.maxY) <= 0.5
    }

    private func matchesOpening(_ opening: OpeningFrame, notification: Notification,
                                end: CGRect, conversationID: UUID, scrollView: UIScrollView?) -> Bool {
        scrollView != nil && opening.scrollView === scrollView && opening.conversationID == conversationID
            && notification.name != UIResponder.keyboardWillHideNotification
            && matchesFrame(end, opening.frame)
    }

    // The endpoints of a stationary report can round independently. Compare
    // both to the original destination to prevent drift across repeats.
    private func repeatsOpening(_ opening: OpeningFrame, from begin: CGRect, to end: CGRect) -> Bool {
        begin == opening.begin || (matchesFrame(begin, end) && matchesFrame(begin, opening.frame))
    }

    @discardableResult
    func updateViewportTiming(from notification: Notification, mayDeferOpening: Bool,
                              conversationID: UUID, scrollView: UIScrollView?) -> TimeInterval? {
        let info = notification.userInfo
        let duration = (info?[UIResponder.keyboardAnimationDurationUserInfoKey] as? NSNumber)?.doubleValue
        let begin = info?[UIResponder.keyboardFrameBeginUserInfoKey] as? CGRect
        let end = info?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect
        let sameOpening = deferredOpeningFrame.map { opening in
            guard let end else { return false }
            return matchesOpening(opening, notification: notification, end: end,
                                  conversationID: conversationID, scrollView: scrollView)
        } ?? false
        if sameOpening, duration == 0, let begin, let end, let opening = deferredOpeningFrame,
           repeatsOpening(opening, from: begin, to: end) { return nil }

        deferredOpeningFrame = nil
        if let duration, duration.isFinite, duration >= 0 {
            animationDuration = duration
            // Will-change and will-show can describe the same opening on either side of finger-up.
            if duration > 0, mayDeferOpening || (sameOpening && begin != end),
               let scrollView, let end, !end.isEmpty {
                deferredOpeningFrame = OpeningFrame(scrollView: scrollView, conversationID: conversationID, begin: begin, frame: end)
            }
        }
        if let curve = (info?[UIResponder.keyboardAnimationCurveUserInfoKey] as? NSNumber)?.intValue {
            animationCurve = curve
        }
        return duration
    }

    @discardableResult
    func updateInputAnimations(duration: TimeInterval, conversationID: UUID,
                               scrollView: UIScrollView?, notification: Notification, isOpening: Bool,
                               usesGlass: Bool) -> Int {
        guard let inputView, inputView.identity.conversationID == conversationID,
              let window = inputView.window, window === scrollView?.window else {
            translationMotions.removeAll()
            return 0
        }
        let begin = notification.userInfo?[UIResponder.keyboardFrameBeginUserInfoKey] as? CGRect
        let end = notification.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect
        var candidates = translationMotions
        if duration > 0 {
            translationMotions.removeAll()
            let opening: OpeningFrame? = isOpening ? end.map {
                OpeningFrame(scrollView: scrollView, conversationID: conversationID, begin: begin, frame: $0)
            } : nil
            var ancestor: UIView? = inputView
            while let view = ancestor, view !== window {
                for key in view.layer.animationKeys() ?? [] {
                    guard let motion = view.layer.animation(forKey: key) as? CASpringAnimation,
                          let keyPath = motion.keyPath,
                          keyPath == "position" || keyPath == "bounds.origin", motion.isAdditive,
                          motion.duration.isFinite, abs(motion.duration - duration) <= 0.02,
                          let from = (motion.fromValue as? NSValue)?.cgPointValue,
                          let to = (motion.toValue as? NSValue)?.cgPointValue,
                          from.y.isFinite, abs(from.y) > 0.5,
                          abs(from.x) <= 0.5, abs(to.x) <= 0.5, abs(to.y) <= 0.5 else { continue }
                    translationMotions.append(TranslationMotion(
                        opening: opening, input: inputView, window: window, layer: view.layer,
                        identity: inputView.identity, key: key, keyPath: keyPath, from: from, to: to,
                        duration: motion.duration, beginTime: motion.beginTime
                    ))
                }
                ancestor = view.superview
            }
            // A full hide can withdraw a queued opening before it starts.
            // Keep a running or paired spring. Reuse the ownership checks below.
            guard #available(iOS 26.0, *), usesGlass, !isOpening,
                  let begin, let end, !begin.isEmpty, end.minY >= begin.maxY - 0.5,
                  translationMotions.count == 1, let pending = translationMotions.first,
                  pending.beginTime == 0, pending.keyPath == "bounds.origin", pending.from.y < 0,
                  let prior = candidates.first(where: { $0.layer === pending.layer && $0.key == pending.key }),
                  prior.beginTime == 0, let opening = prior.opening,
                  opening.scrollView === scrollView, matchesFrame(opening.frame, begin) else { return 0 }
            candidates = [prior]
        }
        // Remove a superseded opening only on the same input, window and layer.
        var removed = 0
        for recorded in candidates {
            guard recorded.input === inputView, recorded.identity == inputView.identity,
                  recorded.window === window, let layer = recorded.layer,
                  let motion = layer.animation(forKey: recorded.key) as? CASpringAnimation,
                  motion.keyPath == recorded.keyPath, motion.isAdditive,
                  abs(motion.duration - recorded.duration) <= 0.001,
                  (motion.fromValue as? NSValue)?.cgPointValue == recorded.from,
                  (motion.toValue as? NSValue)?.cgPointValue == recorded.to,
                  recorded.beginTime == 0 || motion.beginTime == 0
                    || abs(motion.beginTime - recorded.beginTime) <= 0.001 else { continue }
            // A reused editor/layer must still be in this exact ancestor chain.
            var ancestor: UIView? = inputView
            while let view = ancestor, view !== window, view.layer !== layer {
                ancestor = view.superview
            }
            guard let ancestor, ancestor !== window, ancestor.layer === layer else { continue }
            // Even with a settled transcript, the composer can still be moving.
            // A duplicate has no new destination. Keep the live spring and its
            // record so a later real interruption can still cancel it.
            if let opening = recorded.opening, let begin, let end,
               matchesOpening(opening, notification: notification, end: end,
                              conversationID: conversationID, scrollView: scrollView),
               repeatsOpening(opening, from: begin, to: end) { return removed }
            layer.removeAnimation(forKey: recorded.key)
            removed += 1
        }
        if duration == 0 || removed > 0 { translationMotions.removeAll() }
        return removed
    }

    func animateViewport(in scrollView: UIScrollView, conversationID: UUID,
                         duration: TimeInterval, animations: @escaping () -> Void) -> Bool {
        guard let inputView, inputView.identity.conversationID == conversationID,
              let window = inputView.window, window === scrollView.window else { return false }
        var ancestor: UIView? = inputView
        while let view = ancestor, view !== window {
            for key in view.layer.animationKeys() ?? [] {
                guard let spring = view.layer.animation(forKey: key) as? CASpringAnimation,
                      spring.keyPath == "position" || spring.keyPath == "bounds.origin",
                      abs(spring.duration - duration) <= 0.02,
                      spring.mass.isFinite, spring.mass > 0,
                      spring.stiffness.isFinite, spring.stiffness > 0,
                      spring.damping.isFinite, spring.damping >= 0,
                      spring.initialVelocity.isFinite else { continue }
                // Supply the keyboard's physical curve before UIKit creates
                // both the viewport motion and its scroll-edge compensation.
                // SwiftUI's public Spring converts physical parameters into
                // UIView's perceptual duration without fitting a new curve.
                let timing = Spring(mass: spring.mass, stiffness: spring.stiffness,
                                    damping: spring.damping, allowOverDamping: true)
                guard timing.duration.isFinite, timing.duration > 0,
                      timing.bounce.isFinite, (-1...1).contains(timing.bounce) else { continue }
                UIView.animate(springDuration: timing.duration,
                               bounce: CGFloat(timing.bounce),
                               initialSpringVelocity: CGFloat(spring.initialVelocity),
                               delay: 0,
                               options: [.allowUserInteraction, .overrideInheritedDuration],
                               animations: animations)
                return true
            }
            ancestor = view.superview
        }
        return false
    }

}

/// Covers a favorite jump, or keeps the old transcript visible during a generation edit.
/// Both release through the existing measured landing and cancellation paths.
@MainActor
private final class MessageViewportTransitionCoordinator {
    private var activeToken: UUID?
    private var activeRequestID: UUID?
    private var overlayView: UIView?
    private var revealAnimator: UIViewPropertyAnimator?
    private var timeoutTask: Task<Void, Never>?
    private var sequence: UInt64 = 0

    var hasActiveWork: Bool { overlayView != nil }

    func coverTranscript(_ view: UIView?, compositedIn surface: UIView?, perform operation: @escaping (UUID?) -> Void) {
        cancelAll(reason: "newGeneration")
        guard RegenerationViewportTransitionFeature.isEnabled,
              let view, view.window != nil, let hostView = view.superview,
              let surface, view.isDescendant(of: surface),
              view.bounds.width > 1, view.bounds.height > 1 else {
            operation(nil)
            return
        }
        // Render the presenting chat surface, then crop to the transcript.
        // Its real background is needed to composite UIKit's sampled edge
        // effect once. Capturing the transparent transcript alone duplicates
        // edge text; capturing the window would include menus and sheets.
        let captureRect = view.convert(view.bounds, to: surface)
        let format = UIGraphicsImageRendererFormat()
        format.scale = view.traitCollection.displayScale
        var didDraw = false
        let image = UIGraphicsImageRenderer(size: captureRect.size, format: format).image { context in
            context.cgContext.translateBy(x: -captureRect.minX, y: -captureRect.minY)
            didDraw = surface.drawHierarchy(in: surface.bounds, afterScreenUpdates: false)
        }
        guard didDraw else { operation(nil); return }
        let snapshot = UIImageView(image: image)
        let frame = view.convert(view.bounds, to: hostView)
        guard !frame.isEmpty, !frame.isInfinite,
              frame.origin.x.isFinite, frame.origin.y.isFinite else {
            operation(nil)
            return
        }
        let overlay = UIView(frame: frame)
        overlay.clipsToBounds = true
        overlay.isUserInteractionEnabled = true
        overlay.accessibilityElementsHidden = true
        snapshot.frame = overlay.bounds
        snapshot.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        overlay.addSubview(snapshot)
        hostView.insertSubview(overlay, aboveSubview: view)
        overlayView = overlay
        sequence &+= 1
        let token = UUID()
        activeToken = token
        scheduleTimeout(for: token)
        ChatBottomTrace.log("GENERATION_TRANSCRIPT_SNAPSHOT")
        operation(token)
    }

    func activate(from scrollView: UIScrollView?, coveringWith color: UIColor) -> UUID? {
        guard RegenerationViewportTransitionFeature.isEnabled, !hasActiveWork,
              let scrollView, let hostView = scrollView.superview, scrollView.window != nil,
              scrollView.bounds.width > 1, scrollView.bounds.height > 1 else { return nil }
        let frame = scrollView.convert(scrollView.bounds, to: hostView)
        guard !frame.isEmpty, !frame.isInfinite, frame.origin.x.isFinite, frame.origin.y.isFinite else { return nil }

        let overlay = UIView()
        overlay.backgroundColor = color
        overlay.frame = frame
        overlay.clipsToBounds = true
        overlay.isUserInteractionEnabled = true
        overlay.accessibilityElementsHidden = true
        hostView.insertSubview(overlay, aboveSubview: scrollView)
        overlayView = overlay
        sequence &+= 1
        let token = UUID()
        activeToken = token
        scheduleTimeout(for: token)
        ChatBottomTrace.log(
            "FAVORITE_VIEWPORT_TRANSITION_ACTIVATED"
                + " token=\(ChatBottomTrace.shortID(token))"
        )
        return token
    }

    func bind(_ token: UUID, to requestID: UUID) {
        guard activeToken == token,
              hasActiveWork else { return }
        activeRequestID = requestID
        ChatBottomTrace.log(
            "REGENERATION_VIEWPORT_TRANSITION_BOUND"
                + " token=\(ChatBottomTrace.shortID(token))"
                + " request=\(ChatBottomTrace.shortID(requestID))"
        )
    }

    func owns(requestID: UUID) -> Bool {
        activeRequestID == requestID && hasActiveWork
    }

    func reveal(requestID: UUID, reason: String) {
        guard activeRequestID == requestID else { return }
        revealActive(reason: reason)
    }

    func cancelAll(reason: String) {
        guard hasActiveWork || revealAnimator != nil else { return }
        sequence &+= 1
        timeoutTask?.cancel()
        timeoutTask = nil
        revealAnimator?.stopAnimation(true)
        revealAnimator = nil
        overlayView?.removeFromSuperview()
        overlayView = nil
        activeToken = nil
        activeRequestID = nil
        ChatBottomTrace.log(
            "REGENERATION_VIEWPORT_TRANSITION_CANCEL reason=\(reason)"
        )
    }

    private func scheduleTimeout(for token: UUID) {
        timeoutTask?.cancel()
        timeoutTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: .milliseconds(1500))
            } catch {
                return
            }
            guard !Task.isCancelled,
                  let self,
                  self.activeToken == token else { return }
            self.revealActive(reason: "timeout")
        }
    }

    private func revealActive(reason: String) {
        guard revealAnimator == nil, hasActiveWork else { return }
        let overlayView = overlayView
        sequence &+= 1
        let revealSequence = sequence
        timeoutTask?.cancel()
        timeoutTask = nil
        activeToken = nil
        activeRequestID = nil

        let reducesMotion = UIAccessibility.isReduceMotionEnabled
        let animator = UIViewPropertyAnimator(
            duration: reducesMotion ? 0.12 : 0.20,
            curve: .easeInOut
        )
        animator.addAnimations {
            overlayView?.alpha = 0
            if !reducesMotion {
                overlayView?.transform = CGAffineTransform(
                    translationX: 0,
                    y: -10
                )
            }
        }
        animator.addCompletion { [weak self, weak overlayView] _ in
            overlayView?.removeFromSuperview()
            guard let self,
                  self.sequence == revealSequence else { return }
            self.revealAnimator = nil
            self.overlayView = nil
        }
        revealAnimator = animator
        ChatBottomTrace.log(
            "REGENERATION_VIEWPORT_TRANSITION_REVEAL"
                + " reason=\(reason)"
                + " reduceMotion=\(reducesMotion)"
        )
        animator.startAnimation()
    }
}

/// Holds the concrete drawer-list scroll view without making its native state
/// observable by SwiftUI. Horizontal drawer ownership still uses the proven
/// `.scrollDisabled` gate; this coordinator only normalizes a top-edge return
/// that is already in flight when the drawer begins closing.
@MainActor
private final class DrawerListTopReturnCoordinator {
    private(set) weak var scrollView: UIScrollView?
    private weak var registrationOwner: AnyObject?
    private weak var animatingScrollView: UIScrollView?
    private weak var immediatelyLockedScrollView: UIScrollView?
    private var animator: UIViewPropertyAnimator?
    private var animationSequence: UInt64 = 0
    private var isDrawerGestureLockActive = false
    private var isStatusBarScrollToTopEnabled = false

    func register(_ scrollView: UIScrollView, owner: AnyObject) {
        guard self.scrollView !== scrollView
                || registrationOwner !== owner else { return }
        clearRegistration(
            preservingImmediateLock: isDrawerGestureLockActive
        )
        self.scrollView = scrollView
        registrationOwner = owner
        scrollView.scrollsToTop = isStatusBarScrollToTopEnabled
    }

    func unregister(_ scrollView: UIScrollView, owner: AnyObject) {
        guard self.scrollView === scrollView,
              registrationOwner === owner else { return }
        scrollView.scrollsToTop = false
        clearRegistration(
            preservingImmediateLock: isDrawerGestureLockActive
        )
    }

    /// Gives the status-bar action to the visible surface only. This changes
    /// once at the drawer's semantic open/close boundary, never while its
    /// presentation progress animates frame by frame.
    func setStatusBarScrollToTopEnabled(_ isEnabled: Bool) {
        isStatusBarScrollToTopEnabled = isEnabled
        scrollView?.scrollsToTop = isEnabled
    }

    /// Gives both close-gesture surfaces the same soft top-edge return while
    /// immediately preventing the drawer list from drifting vertically under
    /// a horizontal finger. The explicit native lock is an immediate bridge;
    /// SwiftUI's existing `.scrollDisabled` remains the authoritative lock.
    func beginSoftTopReturnIfNeeded() {
        // A rapid second close takes over from the exact presentation left by
        // the first return. Invalidate its completion before sampling so the
        // old animator cannot survive a legal-top early return.
        animationSequence &+= 1
        let sequence = animationSequence
        finishActiveReturn(at: .current)

        guard let scrollView,
              scrollView.window != nil,
              scrollView.bounds.height > 0 else { return }

        let restingOffsetY = -scrollView.adjustedContentInset.top
        let capturedOffset = scrollView.contentOffset
        guard capturedOffset.y < restingOffsetY - 0.5 else { return }

        animatingScrollView = scrollView
        immediatelyLockedScrollView = scrollView

        // `isScrollEnabled = false` can clamp an active rubber-band. Restore
        // the captured presentation synchronously, before this run-loop frame
        // commits, then animate the actual UIScrollView bounds to its top edge.
        scrollView.isScrollEnabled = false
        scrollView.setContentOffset(capturedOffset, animated: false)

        let targetOffset = CGPoint(
            x: capturedOffset.x,
            y: restingOffsetY
        )
        guard !UIAccessibility.isReduceMotionEnabled else {
            scrollView.setContentOffset(targetOffset, animated: false)
            animatingScrollView = nil
            return
        }

        let timing = UISpringTimingParameters(dampingRatio: 1)
        let animator = UIViewPropertyAnimator(
            duration: 0.28,
            timingParameters: timing
        )
        animator.addAnimations { [weak scrollView] in
            scrollView?.contentOffset = targetOffset
        }
        animator.addCompletion { [weak self, weak scrollView] _ in
            guard let self,
                  let scrollView,
                  self.animationSequence == sequence,
                  self.scrollView === scrollView else { return }
            self.animator = nil
            self.animatingScrollView = nil
        }
        self.animator = animator
        animator.startAnimation()
    }

    /// A real list pan always wins over the helper. Finishing at the current
    /// presentation lets UIScrollView continue from exactly what the user saw.
    func nativePanDidBegin(in scrollView: UIScrollView) {
        guard self.scrollView === scrollView,
              animatingScrollView === scrollView else { return }
        animationSequence &+= 1
        finishActiveReturn(at: .current)
    }

    /// A rapid closed -> open reversal has no vertical finger to inherit the
    /// presentation, so finish the old return at its legal top before the
    /// drawer becomes visible again.
    func finishSoftTopReturnForDrawerOpening() {
        guard animator != nil else { return }
        animationSequence &+= 1
        let returningScrollView = animatingScrollView
        finishActiveReturn(at: .end)
        clampToRestingTopIfNeeded(returningScrollView)
    }

    /// Mirrors the authoritative SwiftUI gate without replacing it. If probe
    /// identity changes during an owned horizontal drag, keep the concrete
    /// bridge locked until the existing gate is released.
    func setDrawerGestureLockActive(_ isActive: Bool) {
        isDrawerGestureLockActive = isActive
        if !isActive {
            releaseImmediateInteractionLock()
        }
    }

    func reset() {
        isDrawerGestureLockActive = false
        setStatusBarScrollToTopEnabled(false)
        clearRegistration(preservingImmediateLock: false)
    }

    private func clearRegistration(preservingImmediateLock: Bool) {
        animationSequence &+= 1
        let returningScrollView = animatingScrollView
        finishActiveReturn(at: .end)
        clampToRestingTopIfNeeded(returningScrollView)
        clampToRestingTopIfNeeded(immediatelyLockedScrollView)

        if !preservingImmediateLock {
            releaseImmediateInteractionLock()
        }
        scrollView = nil
        registrationOwner = nil
    }

    /// Releases only the immediate UIKit bridge. SwiftUI applies the same
    /// enabled state through `.scrollDisabled(false)` at gesture end.
    private func releaseImmediateInteractionLock() {
        immediatelyLockedScrollView?.isScrollEnabled = true
        immediatelyLockedScrollView = nil
    }

    private func finishActiveReturn(at position: UIViewAnimatingPosition) {
        guard let animator else {
            animatingScrollView = nil
            return
        }
        self.animator = nil
        animatingScrollView = nil

        if animator.state == .active {
            animator.stopAnimation(false)
        }
        if animator.state == .stopped {
            animator.finishAnimation(at: position)
        } else if animator.state == .inactive {
            animator.stopAnimation(true)
        }
    }

    private func clampToRestingTopIfNeeded(_ scrollView: UIScrollView?) {
        guard let scrollView else { return }
        let restingOffsetY = -scrollView.adjustedContentInset.top
        guard scrollView.contentOffset.y < restingOffsetY - 0.5 else { return }
        scrollView.setContentOffset(
            CGPoint(x: scrollView.contentOffset.x, y: restingOffsetY),
            animated: false
        )
    }
}

/// Keeps chat touch arbitration on the concrete UIKit scroll view instead of
/// propagating SwiftUI's `scrollDisabled` environment value through the long
/// transcript. The drawer list keeps its proven SwiftUI gate because disabling
/// its concrete scroll view after gesture recognition didn't reliably cancel
/// diagonal vertical movement on device.
@MainActor
private enum DrawerNativeScrollGate {
    enum Role {
        case chat
    }

    private static let chatScrollViews =
        NSMapTable<UIScrollView, ChatScrollViewRegistration>.weakToWeakObjects()
    private static var isChatDisabled = false

    static func owner(for scrollView: UIScrollView, role: Role) -> ChatScrollViewRegistration? {
        table(for: role).object(forKey: scrollView)
    }

    static func register(_ scrollView: UIScrollView, role: Role, owner: ChatScrollViewRegistration) {
        table(for: role).setObject(owner, forKey: scrollView)
        applyCurrentState(to: scrollView, role: role)
    }

    static func unregister(_ scrollView: UIScrollView, role: Role, owner: ChatScrollViewRegistration) {
        guard self.owner(for: scrollView, role: role) === owner else { return }
        table(for: role).removeObject(forKey: scrollView)
        scrollView.isScrollEnabled = true
        scrollView.scrollsToTop = true
    }

    static func update(isDrawerPresented: Bool, isDrawerGestureActive: Bool) {
        let shouldDisableChat = isDrawerPresented || isDrawerGestureActive

        if isChatDisabled != shouldDisableChat {
            isChatDisabled = shouldDisableChat
            applyCurrentState(to: chatScrollViews, role: .chat)
        }
    }

    static func reset() {
        isChatDisabled = false
        applyCurrentState(to: chatScrollViews, role: .chat)
    }

    private static func table(for role: Role) -> NSMapTable<UIScrollView, ChatScrollViewRegistration> {
        switch role {
        case .chat: chatScrollViews
        }
    }

    private static func applyCurrentState(
        to table: NSMapTable<UIScrollView, ChatScrollViewRegistration>,
        role: Role
    ) {
        for case let scrollView as UIScrollView in table.keyEnumerator().allObjects {
            applyCurrentState(to: scrollView, role: role)
        }
    }

    private static func applyCurrentState(to scrollView: UIScrollView, role: Role) {
        let disabled = switch role {
        case .chat: isChatDisabled
        }
        if scrollView.isScrollEnabled == disabled {
            scrollView.isScrollEnabled = !disabled
        }
        if scrollView.scrollsToTop == disabled {
            scrollView.scrollsToTop = !disabled
        }
    }
}

@MainActor
enum DrawerInlineActionTapGate {
    private static var isDrawerDragActive = false
    private static var suppressActionUntil = Date.distantPast
    private static var activeGestureFailsafe = Date.distantPast

    static func beginDrawerDrag() {
        isDrawerDragActive = true
        activeGestureFailsafe = Date().addingTimeInterval(4)
    }

    static func endDrawerDrag() {
        isDrawerDragActive = false
        suppressActionUntil = Date().addingTimeInterval(0.24)
        activeGestureFailsafe = .distantPast
    }

    static func reset() {
        isDrawerDragActive = false
        suppressActionUntil = .distantPast
        activeGestureFailsafe = .distantPast
    }

    static var allowsAction: Bool {
        let now = Date()
        if isDrawerDragActive {
            if now < activeGestureFailsafe {
                return false
            }
            // Do not leave the actions disabled if iOS interrupts a drag
            // before SwiftUI delivers its normal onEnded callback.
            isDrawerDragActive = false
        }
        return now >= suppressActionUntil
    }
}

/// Tracks displayed drawer progress without publishing a new view update on
/// every animation frame. A gesture that interrupts the spring can
/// then take ownership from the value currently on screen instead of from the
/// spring's already-written logical endpoint.
@MainActor
private final class DrawerPresentationProgressTracker {
    private weak var livePanel: (any DrawerLivePanelMotionReceiver)?
    private var latestProgress: CGFloat = 0
    private var hasProgress = false

    func update(_ progress: CGFloat) {
        latestProgress = progress
        hasProgress = true
        livePanel?.applyDrawerProgress(min(max(progress, 0), 1))
    }

    func attach(_ panel: any DrawerLivePanelMotionReceiver) {
        livePanel = panel
        panel.applyDrawerProgress(resolved(fallback: 0))
    }

    func detach(_ panel: any DrawerLivePanelMotionReceiver) {
        if livePanel === panel { livePanel = nil }
    }

    func resolved(fallback: CGFloat) -> CGFloat {
        min(max(hasProgress ? latestProgress : fallback, 0), 1)
    }
}

@MainActor
private protocol DrawerLivePanelMotionReceiver: AnyObject {
    func applyDrawerProgress(_ progress: CGFloat)
}

@MainActor
@Observable
final class ChatLayoutMetrics {
    fileprivate var messageEditorOwnsKeyboard = false
    fileprivate(set) var windowHeight: CGFloat?
    fileprivate(set) var userTextMaxWidth: CGFloat = 270
    @ObservationIgnored fileprivate weak var window: UIWindow?
    @ObservationIgnored private var panelWidth: CGFloat = 0

    fileprivate func updateWindow(_ window: UIWindow?) {
        if self.window !== window { self.window = window }
        guard let height = window?.bounds.height, height > 0, height != windowHeight else { return }
        windowHeight = height
    }

    fileprivate func updatePanelWidth(_ width: CGFloat) {
        guard width > 0, width.isFinite, width != panelWidth else { return }
        panelWidth = width
        let limit = min(width * 0.64, 270)
        if userTextMaxWidth != limit { userTextMaxWidth = limit }
    }
}

/// Geometry and chrome have separate observation consumers. Motion never
/// replaces the hosting controller's root, conversation, or message hierarchy.
@MainActor
@Observable
private final class DrawerLiveMainPanelConfiguration {
    let layoutMetrics: ChatLayoutMetrics

    init(layoutMetrics: ChatLayoutMetrics) {
        self.layoutMetrics = layoutMetrics
    }

    var cornerRadius: CGFloat = 0
    var isInteractionBlocked = false
    var isPinnedLayout = false
    var sidebarIsVisible = false
    var progress: CGFloat = 0
    var usesVerticalToolbar = false
    var usesOuterDisplaySidebarButton = false
    @ObservationIgnored let chromeDriver = DrawerPanelChromeDriver()
    @ObservationIgnored var onOpenDrawer: () -> Void = {}
    @ObservationIgnored var onCloseDrawer: () -> Void = {}
    @ObservationIgnored var isConversationDrawerClosePending: (UUID) -> Bool = { _ in false }
    @ObservationIgnored var onConversationContentReady: (UUID) -> Void = { _ in }
}

private struct DrawerLiveMainPanelChrome: ViewModifier {
    let configuration: DrawerLiveMainPanelConfiguration

    func body(content: Content) -> some View {
        content.modifier(
            MainChatPanelChrome(
                cornerRadius: configuration.cornerRadius,
                configuration: configuration
            )
        )
    }
}

private struct DrawerLiveMainPanelContent: View {
    let model: AppModel
    let configuration: DrawerLiveMainPanelConfiguration

    var body: some View {
        Group {
            if PadSidebar.isEnabled {
                NavigationStack {
                    NativeAdaptiveChatSurface(configuration: configuration)
                }
                .modifier(DrawerLiveMainPanelChrome(configuration: configuration))
            } else {
                phonePanel
                    .environment(\.usesVerticalChatToolbar, configuration.usesVerticalToolbar)
                    .environment(\.usesOuterDisplaySidebarButton, configuration.usesOuterDisplaySidebarButton)
            }
        }
        // The presented editor has its own keyboard layout guide. The chat
        // behind it must keep its original viewport and native top scroll edge.
        .ignoresSafeArea(.keyboard, edges: configuration.layoutMetrics.messageEditorOwnsKeyboard ? .bottom : [])
        .environment(configuration.layoutMetrics)
        .environment(model)
        .environment(\.locale, AppLocalization.shared.locale)
        .tint(Color(uiColor: model.themeActionUIColor))
        .accentColor(Color(uiColor: model.themeActionUIColor))
        .toggleStyle(SwitchToggleStyle(tint: Color(uiColor: model.themeSwitchUIColor)))
        .appFontEnvironment(model.preferences.appFontPostScriptName)
    }

    private var phonePanel: some View {
        // Keep keyboard layout in the same SwiftUI root as the composer and
        // transcript. Relaying its final inset from the outer root loses the
        // system's intermediate keyboard layout even with a SwiftUI transaction.
        GeometryReader { proxy in
            let insets = proxy.safeAreaInsets
            let size = CGSize(
                width: proxy.size.width + insets.leading + insets.trailing,
                height: proxy.size.height + insets.top + insets.bottom
            )
            MainChatContainer(
                size: size,
                safeAreaInsets: insets,
                onOpenDrawer: { configuration.onOpenDrawer() },
                isConversationDrawerClosePending: { configuration.isConversationDrawerClosePending($0) },
                onConversationContentReady: { configuration.onConversationContentReady($0) }
            )
            .equatable()
            .modifier(DrawerLiveMainPanelChrome(configuration: configuration))
            .offset(x: -insets.leading, y: -insets.top)
        }
    }
}

private extension EnvironmentValues {
    @Entry var usesVerticalChatToolbar = false
    @Entry var usesOuterDisplaySidebarButton = false
}

private struct DuoDrawerToolbar: ViewModifier {
    @State private var hasDeviceHinge = false
    let onToggleSidebar: () -> Void

    func body(content: Content) -> some View {
        if #available(iOS 27.1, *), UIDevice.current.userInterfaceIdiom == .phone {
            Group {
                if hasDeviceHinge {
                    DuoDrawerNavigation(onToggleSidebar: onToggleSidebar) { content }
                } else {
                    content
                }
            }
            .onHingeChange(isEnabled: !hasDeviceHinge) { _, context in
                if context.hinge != nil { hasDeviceHinge = true }
            }
        } else {
            content
        }
    }
}

@available(iOS 27.1, *)
private struct DuoDrawerNavigation<Content: View>: View {
    @Environment(AppModel.self) private var model
    @Environment(\.toolbarVerticalEdge) private var toolbarEdge
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    let onToggleSidebar: () -> Void
    @ViewBuilder var content: () -> Content

    var body: some View {
        let vertical = toolbarEdge != nil
        let outerDisplaySidebar = vertical && horizontalSizeClass == .compact
        NavigationStack {
            content()
                .environment(\.usesVerticalChatToolbar, vertical)
                .environment(\.usesOuterDisplaySidebarButton, outerDisplaySidebar)
                .navigationBarTitleDisplayMode(.inline)
                .toolbarVisibility(vertical ? .visible : .hidden, for: .navigationBar)
                .toolbar {
                    if outerDisplaySidebar && model.messageSelection == nil {
                        ToolbarItem(placement: .cancellationAction) {
                            DrawerMenuButton(action: onToggleSidebar)
                                .accessibilityLabel(L10n.lookup(model.isDrawerPresented ? "关闭聊天列表" : "打开聊天列表"))
                                .accessibilityIdentifier("duo.sidebarToggle")
                        }
                        .axisBehavior(.verticalPreferred)
                        .sharedBackgroundVisibility(.hidden)
                    }
                    if vertical && model.messageSelection == nil {
                        ToolbarItem(placement: .topBarPinnedTrailing) {
                            NewChatHeaderButton()
                                .accessibilityIdentifier("duo.newChat")
                        }
                        .axisBehavior(.verticalPreferred)
                        .sharedBackgroundVisibility(.hidden)
                    }
                }
        }
    }
}

/// The stationary wrapper must not swallow touches in the exposed drawer.
/// UIKit converts points through the live child's transform for hit testing.
private final class DrawerLivePanelPassthroughView: UIView {
    weak var touchShield: DrawerMainPanelTouchShield?

    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        if let touchShield, !touchShield.isHidden {
            guard isUserInteractionEnabled, !isHidden, alpha > 0.01,
                  self.point(inside: point, with: event) else { return nil }
            // While the existing drawer gate owns this surface, the answer
            // depends only on the moved panel's rectangle. Do not enter the
            // hosting view to rebuild chat responders for a blocked touch.
            // A point outside this native child passes to the exposed drawer.
            return touchShield.hitTest(convert(point, to: touchShield), with: event)
        }
        let hit = super.hitTest(point, with: event)
        return hit === self ? nil : hit
    }
}

/// Stable sibling of the live host. Root's existing ancestor drag gesture
/// remains responsible for axis arbitration, interruption and settling.
private final class DrawerMainPanelTouchShield: UIView {
    var onCloseDrawer: () -> Void = {}

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        isHidden = true
        isAccessibilityElement = true
        accessibilityLabel = L10n.lookup("关闭聊天列表")
        accessibilityTraits = .button
        addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(closeDrawer)))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    @objc private func closeDrawer(_ gesture: UITapGestureRecognizer) {
        guard gesture.state == .ended, !isHidden else { return }
        onCloseDrawer()
    }

    override func accessibilityActivate() -> Bool {
        guard !isHidden else { return false }
        onCloseDrawer()
        return true
    }
}

@MainActor
private final class DrawerLiveMainPanelController: UIViewController, DrawerLivePanelMotionReceiver {
    let configuration: DrawerLiveMainPanelConfiguration
    private let host: UIHostingController<DrawerLiveMainPanelContent>
    private let touchShield = DrawerMainPanelTouchShield(frame: .zero)
    private var tracker: DrawerPresentationProgressTracker?
    private var drawerWidth: CGFloat = 0
    private var progress: CGFloat = 0
    private var appliedTranslation: CGFloat?

    init(model: AppModel, configuration: DrawerLiveMainPanelConfiguration) {
        self.configuration = configuration
        host = UIHostingController(rootView: DrawerLiveMainPanelContent(
            model: model,
            configuration: configuration
        ))
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func loadView() {
        let wrapper = DrawerLivePanelPassthroughView()
        appliedTranslation = nil
        wrapper.touchShield = touchShield
        view = wrapper
        view.backgroundColor = .clear
        view.clipsToBounds = false
        addChild(host)
        // This host owns safe-area and keyboard layout for its live content.
        host.view.backgroundColor = .clear
        host.view.clipsToBounds = PadSidebar.isEnabled
        view.addSubview(host.view)
        host.didMove(toParent: self)
        view.addSubview(touchShield)
        touchShield.onCloseDrawer = { [weak configuration] in
            configuration?.onCloseDrawer()
        }
        updateInteractionRouting()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        configuration.layoutMetrics.updateWindow(view.window)
        if !PadSidebar.isEnabled { updatePanelBounds(leading: 0) }
        applyDrawerProgress(progress)
    }

    func connect(tracker: DrawerPresentationProgressTracker, drawerWidth: CGFloat) {
        self.drawerWidth = drawerWidth
        if self.tracker !== tracker {
            self.tracker?.detach(self)
            self.tracker = tracker
            tracker.attach(self)
        } else {
            applyDrawerProgress(tracker.resolved(fallback: progress))
        }
    }

    func applyDrawerProgress(_ progress: CGFloat) {
        self.progress = min(max(progress, 0), 1)
        guard isViewLoaded else { return }
        let offset = drawerWidth * self.progress
        let translation = configuration.isPinnedLayout ? 0 : offset
        if PadSidebar.isEnabled || appliedTranslation != translation {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            if PadSidebar.isEnabled {
                updatePanelBounds(leading: configuration.isPinnedLayout ? offset : 0)
            }
            if appliedTranslation != translation {
                let transform = CGAffineTransform(translationX: translation, y: 0)
                if usesLegacyPhonePanelHitTesting, self.progress == 0 || self.progress == 1 {
                    // UIKit must publish the resting position to SwiftUI's hit testing on iOS 17.
                    host.view.transform = transform
                    touchShield.transform = transform
                } else {
                    // Keep intermediate frames on the layers to avoid relaying out the chat.
                    host.view.layer.setAffineTransform(transform)
                    touchShield.layer.setAffineTransform(transform)
                }
                appliedTranslation = translation
            }
            CATransaction.commit()
        }
        // Only the existing lightweight chrome leaf observes this value.
        let chromeProgress = configuration.isPinnedLayout ? 0 : self.progress
        if configuration.progress != chromeProgress {
            configuration.progress = chromeProgress
            configuration.chromeDriver.update(progress: chromeProgress)
        }
    }

    private func updatePanelBounds(leading: CGFloat) {
        let bounds = CGRect(x: 0, y: 0, width: max(0, view.bounds.width - leading), height: view.bounds.height)
        let center = CGPoint(x: leading + bounds.width / 2, y: view.bounds.midY)
        configuration.layoutMetrics.updatePanelWidth(bounds.width)
        if host.view.bounds != bounds { host.view.bounds = bounds }
        if host.view.center != center { host.view.center = center }
        if touchShield.bounds != bounds { touchShield.bounds = bounds }
        if touchShield.center != center { touchShield.center = center }
    }

    func updateInteractionRouting() {
        let hidden = !configuration.isInteractionBlocked
        if touchShield.isHidden != hidden { touchShield.isHidden = hidden }
    }

    func disconnect() {
        tracker?.detach(self)
        tracker = nil
    }
}

private struct DrawerLiveMainPanelHost: UIViewControllerRepresentable {
    @Environment(ChatLayoutMetrics.self) private var layoutMetrics
    @Environment(\.usesVerticalChatToolbar) private var usesVerticalToolbar
    @Environment(\.usesOuterDisplaySidebarButton) private var usesOuterDisplaySidebarButton
    let model: AppModel
    let drawerWidth: CGFloat
    let cornerRadius: CGFloat
    let isInteractionBlocked: Bool
    let tracker: DrawerPresentationProgressTracker
    let onOpenDrawer: () -> Void
    let onCloseDrawer: () -> Void
    let isConversationDrawerClosePending: (UUID) -> Bool
    let onConversationContentReady: (UUID) -> Void
    var isPinnedLayout = false
    var sidebarIsVisible = false

    func makeUIViewController(context: Context) -> DrawerLiveMainPanelController {
        let configuration = DrawerLiveMainPanelConfiguration(layoutMetrics: layoutMetrics)
        updateConfiguration(configuration)
        let controller = DrawerLiveMainPanelController(model: model, configuration: configuration)
        controller.loadViewIfNeeded()
        controller.connect(tracker: tracker, drawerWidth: drawerWidth)
        return controller
    }

    func updateUIViewController(_ controller: DrawerLiveMainPanelController, context: Context) {
        updateConfiguration(controller.configuration)
        controller.updateInteractionRouting()
        controller.connect(tracker: tracker, drawerWidth: drawerWidth)
    }

    private func updateConfiguration(_ configuration: DrawerLiveMainPanelConfiguration) {
        if configuration.usesVerticalToolbar != usesVerticalToolbar {
            configuration.usesVerticalToolbar = usesVerticalToolbar
        }
        if configuration.usesOuterDisplaySidebarButton != usesOuterDisplaySidebarButton {
            configuration.usesOuterDisplaySidebarButton = usesOuterDisplaySidebarButton
        }
        if configuration.isPinnedLayout != isPinnedLayout { configuration.isPinnedLayout = isPinnedLayout }
        if configuration.sidebarIsVisible != sidebarIsVisible { configuration.sidebarIsVisible = sidebarIsVisible }
        if configuration.cornerRadius != cornerRadius { configuration.cornerRadius = cornerRadius }
        if configuration.isInteractionBlocked != isInteractionBlocked {
            configuration.isInteractionBlocked = isInteractionBlocked
        }
        configuration.onOpenDrawer = onOpenDrawer
        configuration.onCloseDrawer = onCloseDrawer
        configuration.isConversationDrawerClosePending = isConversationDrawerClosePending
        configuration.onConversationContentReady = onConversationContentReady
    }

    static func dismantleUIViewController(_ controller: DrawerLiveMainPanelController, coordinator: Void) {
        controller.disconnect()
    }
}

/// A leaf-scoped continuation channel for drawer settling. Root keeps this
/// stable reference; visual leaves read progress while the native panel
/// receives the displayed position through DrawerPresentationProgressTracker.
@MainActor
@Observable
private final class DrawerDetachedMainPanelProgress {
    private(set) var isActive = false
    private(set) var drivesDrawer = false
    private(set) var isWindowResize = false
    private(set) var progress: CGFloat?

    func begin(at progress: CGFloat, drivesDrawer: Bool = false, forWindowResize: Bool = false) {
        isWindowResize = forWindowResize
        isActive = true
        self.drivesDrawer = drivesDrawer
        self.progress = min(max(progress, 0), 1)
    }

    func update(_ progress: CGFloat) {
        guard isActive else { return }
        self.progress = min(max(progress, 0), 1)
    }

    func clear() {
        isActive = false
        drivesDrawer = false
        isWindowResize = false
        progress = nil
    }
}

/// Root observes the start/end of finger tracking, while visual leaves observe
/// the changing progress. Keeping the initial value stable avoids invalidating
/// the root's GeometryReader for every sample of an already-owned gesture.
@MainActor
@Observable
private final class DrawerFingerTrackingProgress {
    private(set) var initialProgress: CGFloat?
    private(set) var progress: CGFloat?

    var isActive: Bool { initialProgress != nil }

    func set(_ value: CGFloat?) {
        let clamped = value.map { min(max($0, 0), 1) }
        if progress == nil || clamped == nil {
            if initialProgress != clamped { initialProgress = clamped }
        }
        if progress != clamped { progress = clamped }
    }
}

/// During finger tracking and automatic settle, this leaf reads progress
/// directly. Root therefore stays out of the sample update path while the
/// accepted drawer content, wallpaper, gestures, and hit-testing remain intact.
private struct DrawerLeafProgressConversationDrawer: View {
    let width: CGFloat
    let baseProgress: CGFloat
    let fingerProgress: DrawerFingerTrackingProgress
    let settleProgress: DrawerDetachedMainPanelProgress
    let backgroundTrailingExtension: CGFloat
    let safeAreaInsets: EdgeInsets
    let gestureActivity: DrawerGestureActivity
    let topReturnCoordinator: DrawerListTopReturnCoordinator
    let onRequestClose: () -> Void
    let onRequestCloseAfterConversationReady: (UUID) -> Void
    var isPinnedLayout = false

    var body: some View {
        let motion: DrawerContentMotionModifier
        if PadSidebar.isEnabled {
            let leafProgress = settleProgress.drivesDrawer ? settleProgress.progress : nil
            motion = DrawerContentMotionModifier(
                progress: min(max(leafProgress ?? fingerProgress.progress ?? baseProgress, 0), 1),
                settleProgress: settleProgress
            )
        } else {
            // The phone uses progress only for the content fade and parallax.
            motion = DrawerContentMotionModifier(
                progress: baseProgress,
                settleProgress: settleProgress,
                fingerProgress: fingerProgress
            )
        }

        return ConversationDrawer(
            width: width,
            motion: motion,
            backgroundTrailingExtension: backgroundTrailingExtension,
            safeAreaInsets: safeAreaInsets,
            gestureActivity: gestureActivity,
            topReturnCoordinator: topReturnCoordinator,
            onRequestClose: onRequestClose,
            onRequestCloseAfterConversationReady: onRequestCloseAfterConversationReady,
            isPinnedLayout: isPinnedLayout
        )
    }
}

// Keep the iPhone drawer when selecting the navigation style. Within the iPad
// presentation, the window width decides whether a column is pinned.
@MainActor
private enum PadSidebar {
    static let isEnabled = UIDevice.current.userInterfaceIdiom == .pad

    static var placesOpenSidebarAboveChat: Bool {
        if #available(iOS 18.0, *) { return false }
        return isEnabled
    }
}

@MainActor private let usesLegacyPhonePanelHitTesting: Bool = {
    if #available(iOS 18.0, *) { return false }
    return UIDevice.current.userInterfaceIdiom == .phone
}()

private struct LegacyPhonePanelHitArea: ViewModifier {
    let exposedDrawerWidth: CGFloat

    @ViewBuilder
    func body(content: Content) -> some View {
        if usesLegacyPhonePanelHitTesting {
            // On iOS 17 the SwiftUI host still receives touches where its UIKit panel used to be.
            content.contentShape(
                exposedDrawerWidth > 0 ? .interaction : [],
                Rectangle().offset(x: exposedDrawerWidth, y: 0)
            )
        } else {
            content
        }
    }
}

private struct SystemChatNavigationKey: EnvironmentKey {
    static let defaultValue = false
}

private extension EnvironmentValues {
    var usesSystemChatNavigation: Bool {
        get { self[SystemChatNavigationKey.self] }
        set { self[SystemChatNavigationKey.self] = newValue }
    }
}

/// The same sidebar remains mounted in compact drawer and pinned layouts.
private struct NativeAdaptiveSidebarContent: View, Equatable {
    let motion: DrawerContentMotionModifier
    let width: CGFloat
    let isPinnedLayout: Bool
    let gestureActivity: DrawerGestureActivity
    let topReturnCoordinator: DrawerListTopReturnCoordinator
    let onRequestClose: () -> Void
    let onRequestCloseAfterConversationReady: (UUID) -> Void

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.motion.progress == rhs.motion.progress
            && lhs.motion.settleProgress === rhs.motion.settleProgress
            && lhs.width == rhs.width
            && lhs.isPinnedLayout == rhs.isPinnedLayout
            && lhs.gestureActivity === rhs.gestureActivity
            && lhs.topReturnCoordinator === rhs.topReturnCoordinator
    }

    var body: some View {
        NavigationStack {
            GeometryReader { geometry in
                ConversationDrawerContent(
                    width: geometry.size.width,
                    safeAreaInsets: .init(),
                    gestureActivity: gestureActivity,
                    topReturnCoordinator: topReturnCoordinator,
                    onRequestClose: onRequestClose,
                    onRequestCloseAfterConversationReady: onRequestCloseAfterConversationReady,
                    usesNativeSidebarNavigation: true
                )
                .equatable()
                .modifier(motion)
                .background {
                    SidebarBackgroundView(referenceWidth: geometry.size.width)
                        .equatable()
                        .ignoresSafeArea()
                }
            }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if #available(iOS 26.0, *) {
                    ToolbarItem(placement: .topBarLeading) { sidebarTitle }
                        .sharedBackgroundVisibility(.hidden)
                } else {
                    ToolbarItem(placement: .topBarLeading) { sidebarTitle }
                }
                if !isPinnedLayout {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button(action: onRequestClose) { Image(systemName: "xmark").modifier(motion) }
                            .accessibilityLabel(L10n.lookup("关闭聊天列表"))
                    }
                }
            }
        }
        .frame(width: width)
        .accessibilityIdentifier("nativeSidebar.content")
    }

    private var sidebarTitle: some View {
        Text(verbatim: "Mocca")
            .font(.title2.weight(.semibold))
            .foregroundStyle(.primary)
            .fixedSize(horizontal: true, vertical: false)
            .padding(.leading, 12)
            .accessibilityAddTraits(.isHeader)
            .modifier(motion)
    }
}

private struct NativeSidebarFooter: View {
    let showsGroupCreator: Bool
    let onCreateGroup: () -> Void
    let onFavorites: () -> Void
    let onSettings: () -> Void

    var body: some View {
        HStack(spacing: 16) {
            if showsGroupCreator {
                Button(action: onCreateGroup) {
                    Image(systemName: "plus.bubble")
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel(L10n.lookup("创建群聊"))
                .accessibilityIdentifier("drawer.createGroupChat")
            }
            Button(action: onFavorites) {
                Label(L10n.lookup("bookmarks.title"), systemImage: "bookmark")
                    .frame(maxWidth: .infinity, minHeight: 44)
            }
            Button(action: onSettings) {
                Label(L10n.lookup("设置"), systemImage: "gearshape")
                    .frame(maxWidth: .infinity, minHeight: 44)
            }
        }
        .font(.system(size: 14))
        .foregroundStyle(.secondary)
        .buttonStyle(.plain)
        .padding(.horizontal, 16)
        .padding(.top, 8)
        .padding(.bottom, 6)
        .background(.regularMaterial)
        .overlay(alignment: .top) { Divider() }
    }
}

private struct NativeSidebarToggleGlyph: Shape {
    func path(in rect: CGRect) -> Path {
        let scale = rect.width / 22
        let inset = 0.8 * scale
        let outline = rect.insetBy(dx: inset, dy: inset)
        var path = Path(roundedRect: outline, cornerRadius: 3.2 * scale)
        let dividerX = rect.minX + 7.3 * scale
        path.move(to: CGPoint(x: dividerX, y: outline.minY))
        path.addLine(to: CGPoint(x: dividerX, y: outline.maxY))
        return path
    }
}

private struct NativeSidebarToggleIcon: View {
    @Environment(\.layoutDirection) private var layoutDirection
    @ScaledMetric(relativeTo: .body) private var iconWidth: CGFloat = 22

    var body: some View {
        NativeSidebarToggleGlyph()
            .stroke(Color.primary, style: StrokeStyle(
                lineWidth: iconWidth * 1.6 / 22,
                lineCap: .round,
                lineJoin: .round
            ))
            .frame(width: iconWidth, height: iconWidth * 18 / 22)
            .scaleEffect(x: layoutDirection == .rightToLeft ? -1 : 1, y: 1)
            .frame(width: max(24, iconWidth), height: max(24, iconWidth * 18 / 22))
            .accessibilityHidden(true)
    }
}

private struct NativeAdaptiveChatSurface: View {
    @Environment(AppModel.self) private var model
    let configuration: DrawerLiveMainPanelConfiguration

    var body: some View {
        ChatView(
            topSafeAreaInset: 0,
            onOpenDrawer: { configuration.onOpenDrawer() },
            isConversationDrawerClosePending: { configuration.isConversationDrawerClosePending($0) },
            onConversationContentReady: { configuration.onConversationContentReady($0) }
        )
        .environment(\.usesSystemChatNavigation, true)
        .background(Color(uiColor: model.themeSurfaceUIColor))
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden()
        .toolbar {
            if model.messageSelection != nil {
                if #available(iOS 26.0, *) {
                    ToolbarItem(placement: .topBarLeading) { DrawerMenuButton(action: configuration.onOpenDrawer) }
                        .sharedBackgroundVisibility(.hidden)
                } else {
                    ToolbarItem(placement: .topBarLeading) { DrawerMenuButton(action: configuration.onOpenDrawer) }
                }
            } else {
                ToolbarItem(placement: .topBarLeading) {
                    Button(action: { configuration.onOpenDrawer() }) {
                        NativeSidebarToggleIcon()
                    }
                    .accessibilityLabel(L10n.lookup(configuration.sidebarIsVisible ? "关闭聊天列表" : "打开聊天列表"))
                    .accessibilityIdentifier("nativeSidebar.toggle")
                }
                ToolbarItem(placement: .principal) {
                    if model.preferences.showChatHeaderAssistantPill {
                        CalendarPill()
                    }
                }
                if #available(iOS 26.0, *) {
                    ToolbarItem(placement: .topBarTrailing) {
                        NewChatHeaderButton()
                    }
                    .sharedBackgroundVisibility(.hidden)
                } else {
                    ToolbarItem(placement: .topBarTrailing) {
                        NewChatHeaderButton()
                    }
                }
            }
        }
        .accessibilityIdentifier("nativeSidebar.detail")
    }
}

struct RootView: View {
    @State private var layoutMetrics = ChatLayoutMetrics()
    @Environment(AppModel.self) private var model
    @Environment(\.scenePhase) private var scenePhase
    @State private var drawerFingerProgress = DrawerFingerTrackingProgress()
    // Event handlers keep their existing takeover/release semantics. Only the
    // visual leaves read this changing value while SwiftUI evaluates a body.
    private var drawerDragProgress: CGFloat? {
        get { drawerFingerProgress.progress }
        nonmutating set { drawerFingerProgress.set(newValue) }
    }
    @State private var drawerDragStartProgress: CGFloat = 0
    @State private var drawerDragActivationTranslationX: CGFloat = 0
    @State private var drawerSettleTask: Task<Void, Never>?
    @State private var drawerSettleSequence: UInt64 = 0
    @State private var drawerSettleDriver = DrawerSettleDisplayLinkDriver()
    @State private var drawerGestureLocked: Bool?
    @State private var drawerGestureActivity = DrawerGestureActivity()
    private var isDrawerGestureActive: Bool {
        get { drawerGestureActivity.active }
        nonmutating set { drawerGestureActivity.active = newValue }
    }
    @State private var pendingDrawerCloseConversationID: UUID?
    @State private var drawerPresentationProgressTracker = DrawerPresentationProgressTracker()
    @State private var detachedMainPanelProgress = DrawerDetachedMainPanelProgress()
    @State private var drawerListTopReturnCoordinator = DrawerListTopReturnCoordinator()
    @State private var didScheduleDrawerTrackedLayerAutoOpen = false
    @State private var adaptiveSidebarIsWide = false
    @State private var pinnedSidebarVisible = true
    private var sidebarIsPresented: Bool {
        PadSidebar.isEnabled && adaptiveSidebarIsWide ? pinnedSidebarVisible : model.isDrawerPresented
    }
    private let drawerGestureIntentDistance: CGFloat = 18
    private let drawerGestureAxisRatio: CGFloat = 1.75

    var body: some View {
        @Bindable var model = model
        GeometryReader { proxy in
            let safeAreaInsets = proxy.safeAreaInsets
            let fullSize = CGSize(
                width: proxy.size.width + safeAreaInsets.leading + safeAreaInsets.trailing,
                height: proxy.size.height + safeAreaInsets.top + safeAreaInsets.bottom
            )
            // Finish sliding the column closed before handing its space to the compact drawer.
            let isPinnedLayout = PadSidebar.isEnabled
                && (adaptiveSidebarIsWide || detachedMainPanelProgress.isWindowResize)
            let drawerWidth = isPinnedLayout ? 320 : min(fullSize.width * 0.78, 390)
            let settledProgress: CGFloat = (isPinnedLayout ? pinnedSidebarVisible : model.isDrawerPresented) ? 1 : 0
            let drawerProgress = min(max(drawerFingerProgress.initialProgress ?? settledProgress, 0), 1)
            let drawerVisible = drawerFingerProgress.isActive || detachedMainPanelProgress.isActive
                || drawerProgress > 0.001 || (isPinnedLayout ? pinnedSidebarVisible : model.isDrawerPresented)
            let sidebarIsOpenAtRest = settledProgress == 1
                && !drawerFingerProgress.isActive && !detachedMainPanelProgress.isActive
            // On iPadOS 17 the full-window chat host catches hits in the exposed sidebar.
            let sidebarIsFrontmost = PadSidebar.placesOpenSidebarAboveChat && sidebarIsOpenAtRest
            // iPad keeps a straight column edge; the existing phone card stays unchanged.
            let chatCornerRadius: CGFloat = !PadSidebar.isEnabled && drawerVisible ? 44 : 0

            ZStack(alignment: .leading) {
                DrawerLeafProgressConversationDrawer(
                    width: drawerWidth,
                    baseProgress: drawerProgress,
                    fingerProgress: drawerFingerProgress,
                    settleProgress: detachedMainPanelProgress,
                    backgroundTrailingExtension: chatCornerRadius,
                    safeAreaInsets: safeAreaInsets,
                    gestureActivity: drawerGestureActivity,
                    topReturnCoordinator: drawerListTopReturnCoordinator,
                    onRequestClose: closeDrawerAfterSelection,
                    onRequestCloseAfterConversationReady: requestDrawerCloseAfterConversationReady,
                    isPinnedLayout: isPinnedLayout
                )
                .frame(width: PadSidebar.isEnabled ? drawerWidth : nil, height: fullSize.height)
                .offset(x: -safeAreaInsets.leading, y: -safeAreaInsets.top)
                .allowsHitTesting(drawerVisible)
                .accessibilityHidden(!drawerVisible)
                .zIndex(sidebarIsFrontmost ? 3 : 1)

                DrawerInteractionMainPanelHost(
                    model: model,
                    drawerWidth: drawerWidth,
                    cornerRadius: chatCornerRadius,
                    activity: drawerGestureActivity,
                    tracker: drawerPresentationProgressTracker,
                    onOpenDrawer: openDrawerFromButton,
                    onCloseDrawer: closeDrawerAnimated,
                    isConversationDrawerClosePending: isDrawerClosePending,
                    onConversationContentReady: handleConversationContentReady,
                    isPinnedLayout: isPinnedLayout,
                    sidebarIsVisible: drawerVisible,
                    isSettling: detachedMainPanelProgress.isActive
                )
                .frame(width: fullSize.width, height: fullSize.height)
                .modifier(LegacyPhonePanelHitArea(exposedDrawerWidth: sidebarIsOpenAtRest ? drawerWidth : 0))
                .offset(x: -safeAreaInsets.leading, y: -safeAreaInsets.top)
                .zIndex(2)
            }
            .frame(width: fullSize.width, height: fullSize.height, alignment: .leading)
            .background {
                drawerPanBridge(
                    drawerWidth: drawerWidth,
                    baseProgress: drawerProgress,
                    leadingInset: safeAreaInsets.leading
                )
            }
            .background(Color(uiColor: model.themeSurfaceUIColor).ignoresSafeArea())
            .onChange(of: fullSize.width, initial: true) { previous, width in
                updateAdaptiveSidebarLayout(width: width, previousWidth: previous)
            }
        }
        .modifier(DuoDrawerToolbar {
            if model.isDrawerPresented { closeDrawerAnimated() } else { openDrawerFromButton() }
        })
        .tint(Color(uiColor: model.themeActionUIColor))
        .accentColor(Color(uiColor: model.themeActionUIColor))
        .background(Color(uiColor: model.themeSurfaceUIColor).ignoresSafeArea())
        .overlay(alignment: .top) {
            VoicePlaybackOverlay()
                .zIndex(30)
        }
        .messageImagePreview($model.messageImagePreview)
        .sheet(isPresented: $model.isProviderSettingsPresented) {
            ProviderSettingsView()
        }
        .sheet(isPresented: $model.isModelSelectorPresented) {
            if model.selectedConversationIsGroupChat,
               let conversationID = model.selectedConversation?.id {
                GroupChatMembersView(conversationID: conversationID)
            } else {
                ModelSelectorView(
                    selectedSelection: model.effectiveModelContext?.selection,
                    screenTitle: L10n.lookup("聊天模型"),
                    chatOnly: true,
                    onSelect: { selection in
                        guard let selection else { return }
                        model.selectChatModelForCurrentAssistant(selection)
                    }
                )
            }
        }
        .sheet(isPresented: $model.isAssistantSelectorPresented) {
            AssistantSelectorView()
        }
        .sheet(item: $model.settingsEntryPoint) { entryPoint in
            SettingsView(entryPoint: entryPoint)
        }
        .sheet(isPresented: $model.isFavoritesPresented) {
            FavoriteMessagesView()
        }
        .sheet(isPresented: $model.isCalendarPresented) {
            MoccaCalendarView()
        }
        .fullScreenCover(isPresented: $model.isFirstRunModelSetupPresented) {
            FirstRunModelSetupView {
                model.dismissFirstRunModelSetup()
            }
            .interactiveDismissDisabled()
        }
        .onAppear {
            model.applyAppearanceMode()
            if PadSidebar.isEnabled {
                model.setDrawerPresented(false, playHaptic: false)
                model.setDrawerStreamingTextDisplaySuspended(false)
                DrawerNativeScrollGate.reset()
            }
            DrawerHighRefreshLease.prepare()
            detachedMainPanelProgress.clear()
            drawerPresentationProgressTracker.update(sidebarIsPresented ? 1 : 0)
            model.setDrawerStreamingTextDisplaySuspended(
                model.isDrawerPresented
            )
            syncDrawerNativeScrollGate()
#if targetEnvironment(simulator)
            if !didScheduleDrawerTrackedLayerAutoOpen,
               ProcessInfo.processInfo.arguments.contains(where: {
                   $0 == "-diagnoseDrawerTrackedLayerAutoOpen"
                       || $0 == "-diagnoseDrawerTrackedLayerAutoCycle"
               }) {
                didScheduleDrawerTrackedLayerAutoOpen = true
                DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                    openDrawerFromButton()
                    if ProcessInfo.processInfo.arguments.contains(
                        "-diagnoseDrawerTrackedLayerAutoCycle"
                    ) {
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                            closeDrawerAnimated()
                        }
                    }
                }
            }
#endif
        }
        .onChange(of: scenePhase) { _, phase in
            guard phase != .active else { return }
            finishInterruptedDrawerInteraction()
        }
        .onChange(of: model.isDrawerPresented) { _, isPresented in
            if PadSidebar.isEnabled && adaptiveSidebarIsWide {
                if isPresented {
                    model.setDrawerPresented(false, playHaptic: false)
                    settleDrawer(open: true)
                } else if !isDrawerGestureActive && !detachedMainPanelProgress.isActive {
                    model.setDrawerStreamingTextDisplaySuspended(false)
                    DrawerNativeScrollGate.reset()
                }
                return
            }
            if isPresented {
                model.setDrawerStreamingTextDisplaySuspended(true)
            }
            if !isPresented, detachedMainPanelProgress.isActive {
                // The close settle publishes false after its first frame. Keep
                // that driver's spring phase when it already owns the close;
                // only an interrupted or unowned transition needs a rejoin.
                if drawerSettleDriver.activeTargetProgress != 0
                    || isDrawerGestureActive
                    || pendingDrawerCloseConversationID != nil {
                    continueDrawerCloseAfterExternalSemanticChange()
                }
            } else if drawerDragProgress == nil, !detachedMainPanelProgress.isActive {
                drawerPresentationProgressTracker.update(isPresented ? 1 : 0)
            }
            syncDrawerNativeScrollGate()
        }
        .onChange(of: model.selectedConversationID) { _, _ in
            guard !(PadSidebar.isEnabled && adaptiveSidebarIsWide) else { return }
            let visualProgress = drawerPresentationProgressTracker.resolved(
                fallback: model.isDrawerPresented ? 1 : 0
            )
            if visualProgress > 0.001 {
                model.setDrawerStreamingTextDisplaySuspended(true)
            }
        }
        .modifier(BottomToolsPresentationModifier(toolsModel: model.bottomTools))
        .alert(L10n.lookup(model.pendingCacheRecovery == nil ? "请求失败" : "缓存设置不兼容"), isPresented: $model.isErrorPresented) {
            if model.pendingCacheRecovery != nil {
                Button(L10n.lookup("改用官方默认并重试")) { model.resolveCacheRecovery(useOfficialDefault: true) }
                Button(L10n.lookup("保持设置"), role: .cancel) { model.resolveCacheRecovery(useOfficialDefault: false) }
            } else {
                Button(L10n.lookup("好"), role: .cancel) {}
            }
        } message: {
            Text(model.errorMessage)
        }
        .modifier(DuplicateFileConfirmationModifier(confirmation: model.duplicateFiles))
        .modifier(ToolApprovalAlertModifier(model: model, request: model.pendingToolApproval))
        .modifier(LargeFileConfirmationModifier(confirmation: model.largeFileConfirmation))
        .environment(layoutMetrics)
        .onDisappear {
            model.setDrawerStreamingTextDisplaySuspended(false)
            cancelDrawerSettleWork()
            detachedMainPanelProgress.clear()
            drawerListTopReturnCoordinator.reset()
            let semanticEndpoint: CGFloat = sidebarIsPresented ? 1 : 0
            drawerPresentationProgressTracker.update(semanticEndpoint)
            drawerDragProgress = nil
            DrawerFrameTrace.rootDidDisappear()
            DrawerHighRefreshLease.stop()
            isDrawerGestureActive = false
            DrawerNativeScrollGate.reset()
            DrawerViewportRefreshFreeze.reset()
            DrawerInlineActionTapGate.reset()
            pendingDrawerCloseConversationID = nil
        }
    }

    private func updateAdaptiveSidebarLayout(width: CGFloat, previousWidth: CGFloat) {
        guard PadSidebar.isEnabled else { return }
        let wide = width >= 900
        guard adaptiveSidebarIsWide != wide else {
            if width != previousWidth && !detachedMainPanelProgress.isWindowResize {
                let wasTracking = isDrawerGestureActive
                finishInterruptedDrawerInteraction()
                // The same physical contact must not reacquire after a resize.
                if wasTracking { drawerGestureLocked = false }
            }
            return
        }
        let target: CGFloat = wide ? 1 : 0
        let start = drawerPresentationProgressTracker.resolved(fallback: sidebarIsPresented ? 1 : 0)
        let shouldSlide = width != previousWidth && previousWidth > 0 && scenePhase == .active
            && !UIAccessibility.isReduceMotionEnabled && abs(target - start) > 0.001
        let wasTracking = isDrawerGestureActive
        pendingDrawerCloseConversationID = nil
        cancelDrawerSettleWork()
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            detachedMainPanelProgress.clear()
            drawerDragProgress = nil
            drawerGestureLocked = nil
            drawerDragActivationTranslationX = 0
            drawerDragStartProgress = target
            adaptiveSidebarIsWide = wide
            pinnedSidebarVisible = wide
            model.setDrawerPresented(false, playHaptic: false)
            drawerListTopReturnCoordinator.finishSoftTopReturnForDrawerOpening()
            setDrawerGestureActive(false)
            model.setDrawerStreamingTextDisplaySuspended(false)
            DrawerNativeScrollGate.reset()
            DrawerViewportRefreshFreeze.reset()
            if wasTracking { drawerGestureLocked = false }
            if shouldSlide {
                startDrawerSettleProgress(from: start, to: target, forWindowResize: true)
            } else {
                drawerPresentationProgressTracker.update(target)
            }
        }
        DrawerInlineActionTapGate.reset()
        DrawerHighRefreshLease.stop()
    }

    private func cancelDrawerSettleWork(releasingViewportFreeze: Bool = true) {
        drawerSettleSequence &+= 1
        drawerSettleTask?.cancel()
        drawerSettleTask = nil
        drawerSettleDriver.stop()
        // A synchronous replacement settle retains this lease until its own
        // completion. Cancellation without a replacement releases it here.
        if releasingViewportFreeze {
            DrawerViewportRefreshFreeze.setSettling(false)
        }
    }

    /// A system interruption can cancel DragGesture without delivering onEnded.
    /// Finish from the last displayed position before the scene is suspended;
    /// a stable endpoint only needs its pending automatic close cancelled.
    private func finishInterruptedDrawerInteraction() {
        // Content can become ready after deactivation even when no gesture or
        // settle is active. Cancel that intent before the stable-state return;
        // the selected conversation and its loading work remain intact.
        pendingDrawerCloseConversationID = nil
        guard isDrawerGestureActive
                || drawerDragProgress != nil
                || detachedMainPanelProgress.isActive
                || drawerSettleDriver.activeTargetProgress != nil else {
            drawerGestureLocked = nil
            drawerDragActivationTranslationX = 0
            return
        }
        let progress = drawerPresentationProgressTracker.resolved(
            fallback: drawerDragProgress
                ?? detachedMainPanelProgress.progress
                ?? (sidebarIsPresented ? 1 : 0)
        )
        let open = detachedMainPanelProgress.isWindowResize
            ? adaptiveSidebarIsWide
            : (progress == 0.5 ? sidebarIsPresented : progress > 0.5)
        let endpoint: CGFloat = open ? 1 : 0

        // Invalidate delayed semantic commits and stop the display link first,
        // retaining its refresh protection until both visual channels agree.
        cancelDrawerSettleWork(releasingViewportFreeze: false)
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            detachedMainPanelProgress.clear()
            drawerDragProgress = nil
            drawerGestureLocked = nil
            drawerDragStartProgress = endpoint
            drawerDragActivationTranslationX = 0
            // Lifecycle reconciliation has no new user action to vibrate for.
            if PadSidebar.isEnabled && adaptiveSidebarIsWide {
                pinnedSidebarVisible = open
                model.isDrawerPresented = false
            } else {
                model.isDrawerPresented = open
            }
            drawerPresentationProgressTracker.update(endpoint)
            drawerListTopReturnCoordinator.finishSoftTopReturnForDrawerOpening()
            setDrawerGestureActive(false)
            DrawerViewportRefreshFreeze.setSettling(false)
            model.setDrawerStreamingTextDisplaySuspended(open && !(PadSidebar.isEnabled && adaptiveSidebarIsWide))
        }
        DrawerInlineActionTapGate.reset()
        DrawerFrameTrace.sceneDidDeactivate()
        DrawerHighRefreshLease.stop()
    }

    @discardableResult
    private func startDrawerSettleProgress(from start: CGFloat, to target: CGFloat, forWindowResize: Bool = false) -> UInt64 {
        drawerSettleSequence &+= 1
        let sequence = drawerSettleSequence
        DrawerViewportRefreshFreeze.setSettling(true)
        if max(start, target) > 0.001 {
            model.setDrawerStreamingTextDisplaySuspended(true)
        }
        VersionFlashTrace.record(
            "DRAWER_SETTLE_BEGIN"
                + " seq=\(sequence)"
                + " from=\(String(format: "%.5f", Double(start)))"
                + " to=\(String(format: "%.5f", Double(target)))"
        )
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            detachedMainPanelProgress.begin(
                at: start,
                drivesDrawer: true,
                forWindowResize: forWindowResize
            )
            drawerDragProgress = nil
        }
        drawerSettleDriver.start(
            from: start,
            to: target,
            forWindowResize: forWindowResize,
            onProgress: { progress in
                guard drawerSettleSequence == sequence else { return }
                if detachedMainPanelProgress.isActive {
                    detachedMainPanelProgress.update(progress)
                } else {
                    var transaction = Transaction()
                    transaction.disablesAnimations = true
                    withTransaction(transaction) {
                        drawerDragProgress = progress
                    }
                }
                drawerPresentationProgressTracker.update(progress)
            },
            onCompletion: {
                guard drawerSettleSequence == sequence else { return }
                let completedDetachedSettle = detachedMainPanelProgress.isActive
                VersionFlashTrace.record(
                    "DRAWER_SETTLE_COMPLETE"
                        + " seq=\(sequence)"
                        + " target=\(String(format: "%.5f", Double(target)))"
                        + " route=\(completedDetachedSettle ? "main-panel" : "root")"
                )
                if completedDetachedSettle {
                    detachedMainPanelProgress.update(target)
                }
                drawerPresentationProgressTracker.update(target)
                DrawerViewportRefreshFreeze.setSettling(false)
                model.setDrawerStreamingTextDisplaySuspended(target > 0.001 && !(PadSidebar.isEnabled && adaptiveSidebarIsWide))
                if completedDetachedSettle {
                    detachedMainPanelProgress.clear()
                } else {
                    var transaction = Transaction()
                    transaction.disablesAnimations = true
                    withTransaction(transaction) {
                        drawerDragProgress = nil
                    }
                }
            }
        )
        return sequence
    }

    private func drawerPanBridge(
        drawerWidth: CGFloat,
        baseProgress: CGFloat,
        leadingInset: CGFloat
    ) -> some View {
        DrawerPanGestureBridge(
            isEnabled: scenePhase == .active,
            startsInDrawer: { location in
                let progress = drawerPresentationProgressTracker.resolved(fallback: baseProgress)
                return location.x + leadingInset < drawerWidth * progress
            },
            allowsTouch: { touch in
                guard PadSidebar.isEnabled else { return true }
                var view = touch.view
                while let current = view {
                    if current is UIControl || current is UINavigationBar { return false }
                    if let text = current as? UITextView, text.isEditable { return false }
                    view = current.superview
                }
                return true
            },
            onChanged: { value in
                guard scenePhase == .active else { return }
                let dx = value.translation.width
                let dy = value.translation.height
                if drawerGestureLocked == nil {
                    // Native selection owns a touch that is already on its
                    // selected range/handles. Horizontal content likewise owns
                    // a touch that starts inside its real UIScrollView. Keep
                    // the drawer available from every other point in the chat
                    // instead of shrinking it to a screen-edge strip.
                    if (model.isComposerFocused
                        && ComposerTextSelectionInteractionGate.ownsCurrentTouch)
                        || DrawerTextSelectionInteractionGate.ownsCurrentTouch
                        || DrawerHorizontalScrollGate.ownsCurrentTouch {
                        drawerGestureLocked = false
                        setDrawerGestureActive(false)
                        return
                    }
                    guard max(abs(dx), abs(dy)) >= 8 else { return }
                    if abs(dy) > abs(dx) * 1.05 {
                        drawerGestureLocked = false
                        setDrawerGestureActive(false)
                        // Do not let the opening display-link keep reconciling
                        // the drawer while its native list begins a vertical
                        // rubber-band gesture. Preserve the list's own bounce;
                        // only finish the already-authorized opening settle.
                        if value.startedInDrawer {
                            finishDrawerOpeningSettleForVerticalIntentIfNeeded()
                        }
                        return
                    }
                    let isOpeningFromClosed = baseProgress < 0.5
                    guard abs(dx) >= drawerGestureIntentDistance,
                          abs(dx) > abs(dy) * drawerGestureAxisRatio else {
                        return
                    }
                    guard !isOpeningFromClosed || dx > 0 else {
                        drawerGestureLocked = false
                        setDrawerGestureActive(false)
                        return
                    }
                    drawerGestureLocked = true
                    // The finger also takes over an automatic close that is
                    // still waiting for content. Its late readiness callback
                    // must not start a new settle while this touch owns motion.
                    pendingDrawerCloseConversationID = nil
                    model.setDrawerStreamingTextDisplaySuspended(true)
                    drawerDragActivationTranslationX = dx
                    if isOpeningFromClosed {
                        drawerListTopReturnCoordinator
                            .finishSoftTopReturnForDrawerOpening()
                    } else if dx < 0 {
                        drawerListTopReturnCoordinator.beginSoftTopReturnIfNeeded()
                    }
                    setDrawerGestureActive(true)
                    DrawerInlineActionTapGate.beginDrawerDrag()
                    // Freeze an in-flight automatic settle before reading its
                    // latest sampled progress, then let the finger take over
                    // that exact position.
                    cancelDrawerSettleWork()
                    let presentationProgress = drawerPresentationProgressTracker.resolved(
                        fallback: baseProgress
                    )
                    drawerDragStartProgress = presentationProgress
                    adoptDrawerPresentationProgressForRoot(presentationProgress)
                    DrawerHighRefreshLease.begin()
                    DrawerFrameTrace.begin(
                        startProgress: presentationProgress,
                        logicalStartProgress: baseProgress
                    )
                    if isOpeningFromClosed {
                        dismissComposerKeyboardForDrawerOpening()
                    }
                }
                guard drawerGestureLocked == true else { return }
                // The initial translation only establishes horizontal intent.
                // Start visual movement at takeover instead of revealing the
                // accumulated recognition distance in one frame.
                let visualTranslationX = dx - drawerDragActivationTranslationX
                let nextProgress = drawerDragStartProgress
                    + visualTranslationX / max(drawerWidth, 1)
                let clampedProgress = min(max(nextProgress, 0), 1)
                drawerDragProgress = clampedProgress
                drawerPresentationProgressTracker.update(clampedProgress)
            },
            onEnded: { value in
                let dx = value.translation.width
                let didOwnDrawerGesture = drawerGestureLocked == true
                defer {
                    if didOwnDrawerGesture {
                        DrawerInlineActionTapGate.endDrawerDrag()
                        DrawerFrameTrace.touchEnded(finalProgress: drawerDragProgress)
                        DrawerHighRefreshLease.releaseAfterSettle()
                    }
                    drawerDragActivationTranslationX = 0
                    drawerGestureLocked = nil
                    setDrawerGestureActive(false)
                }
                // Direction was decided when this touch took ownership. Keep
                // following that horizontal gesture even if its path later curves.
                guard drawerGestureLocked == true,
                      drawerDragProgress != nil,
                      abs(dx) > drawerGestureIntentDistance else {
                    if drawerGestureLocked == true, drawerDragProgress != nil {
                        settleDrawer(open: sidebarIsPresented)
                    }
                    return
                }
                let currentProgress = min(max(drawerDragProgress ?? drawerDragStartProgress, 0), 1)
                let predictedProgress = min(
                    max(drawerDragStartProgress + value.predictedEndTranslation.width / max(drawerWidth, 1), 0),
                    1
                )
                let meaningfulOpenDrag = dx > 56
                let meaningfulCloseDrag = dx < -44
                let shouldOpen = if drawerDragStartProgress >= 0.5 {
                    if meaningfulCloseDrag {
                        predictedProgress > 0.45
                    } else {
                        currentProgress > 0.44 || predictedProgress > 0.58
                    }
                } else {
                    currentProgress > 0.52 || (meaningfulOpenDrag && predictedProgress > 0.62)
                }
                settleDrawer(open: shouldOpen)
            },
            onCancelled: cancelDrawerFingerTracking
        )
    }

    private func cancelDrawerFingerTracking() {
        defer {
            drawerDragActivationTranslationX = 0
            drawerGestureLocked = nil
            setDrawerGestureActive(false)
        }
        guard drawerGestureLocked == true, let progress = drawerDragProgress else { return }
        DrawerInlineActionTapGate.endDrawerDrag()
        DrawerFrameTrace.touchEnded(finalProgress: progress)
        DrawerHighRefreshLease.releaseAfterSettle()
        settleDrawer(open: progress == 0.5 ? sidebarIsPresented : progress > 0.5)
    }

    private func finishDrawerOpeningSettleForVerticalIntentIfNeeded() {
        guard let targetProgress = drawerSettleDriver.activeTargetProgress,
              targetProgress >= 0.5,
              sidebarIsPresented,
              !detachedMainPanelProgress.isActive else { return }
        let interruptedProgress = drawerPresentationProgressTracker.resolved(
            fallback: drawerDragProgress ?? targetProgress
        )

        // Keep the existing display-link and spring phase alive, but move its
        // remaining output to the native main panel. The left drawer immediately
        // becomes a stable fully-open model and can rubber-band vertically
        // without Root progress writes.
        detachedMainPanelProgress.begin(at: interruptedProgress)

        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            drawerDragProgress = nil
        }
        syncDrawerNativeScrollGate()

        VersionFlashTrace.record(
            "DRAWER_SETTLE_VERTICAL_DETACH"
                + " from=\(String(format: "%.5f", Double(interruptedProgress)))"
                + " target=\(String(format: "%.5f", Double(targetProgress)))"
        )
    }

    private func adoptDrawerPresentationProgressForRoot(_ progress: CGFloat) {
        let clampedProgress = min(max(progress, 0), 1)
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            detachedMainPanelProgress.clear()
            drawerDragProgress = clampedProgress
        }
        drawerPresentationProgressTracker.update(clampedProgress)
    }

    private func setDrawerGestureActive(_ isActive: Bool) {
        isDrawerGestureActive = isActive
        DrawerViewportRefreshFreeze.setDragging(isActive)
        drawerListTopReturnCoordinator
            .setDrawerGestureLockActive(isActive)
        syncDrawerNativeScrollGate()
    }

    private func syncDrawerNativeScrollGate() {
        DrawerNativeScrollGate.update(
            isDrawerPresented: model.isDrawerPresented,
            isDrawerGestureActive: isDrawerGestureActive
        )
        drawerListTopReturnCoordinator.setStatusBarScrollToTopEnabled(
            model.isDrawerPresented && !isDrawerGestureActive
        )
    }

    private func openDrawerFromButton() {
        guard !isDrawerGestureActive else { return }
        if PadSidebar.isEnabled && adaptiveSidebarIsWide {
            settleDrawer(open: !pinnedSidebarVisible)
            return
        }
        guard !model.isDrawerPresented else { return }
        model.setDrawerStreamingTextDisplaySuspended(true)
        pendingDrawerCloseConversationID = nil
        drawerListTopReturnCoordinator
            .finishSoftTopReturnForDrawerOpening()
        dismissComposerKeyboardForDrawerOpening()
        cancelDrawerSettleWork(releasingViewportFreeze: false)
        setDrawerGestureActive(false)
        // The close-side semantic state flips after 9 ms while its visual
        // settle continues. If TopBar is tapped during that tail, reverse from
        // the sampled on-screen position instead of snapping back to zero.
        let currentProgress = min(
            max(
                drawerDragProgress
                    ?? drawerPresentationProgressTracker.resolved(fallback: 0),
                0
            ),
            1
        )
        adoptDrawerPresentationProgressForRoot(currentProgress)
        model.setDrawerPresented(true)
        syncDrawerNativeScrollGate()
        startDrawerSettleProgress(from: currentProgress, to: 1)
    }

    private func closeDrawerAnimated() {
        guard !isDrawerGestureActive else { return }
        settleDrawer(open: false)
    }

    private func closeDrawerAfterSelection() {
        guard !(PadSidebar.isEnabled && adaptiveSidebarIsWide) else { return }
        settleDrawer(open: false, playHaptic: false)
    }

    private func requestDrawerCloseAfterConversationReady(_ conversationID: UUID) {
        guard !(PadSidebar.isEnabled && adaptiveSidebarIsWide) else { return }
        guard model.isDrawerPresented,
              model.selectedConversationID == conversationID else { return }
        pendingDrawerCloseConversationID = conversationID
        VersionFlashTrace.record(
            "DRAWER_CLOSE_ARMED"
                + " conv=\(VersionFlashTrace.identifierToken(conversationID))"
        )
    }

    private func isDrawerClosePending(for conversationID: UUID) -> Bool {
        pendingDrawerCloseConversationID == conversationID
            && model.isDrawerPresented
            && model.selectedConversationID == conversationID
    }

    private func handleConversationContentReady(_ conversationID: UUID) {
        guard pendingDrawerCloseConversationID == conversationID,
              model.isDrawerPresented,
              model.selectedConversationID == conversationID else { return }
        VersionFlashTrace.record(
            "DRAWER_CLOSE_READY"
                + " conv=\(VersionFlashTrace.identifierToken(conversationID))"
        )
        pendingDrawerCloseConversationID = nil
        settleDrawer(open: false, playHaptic: false)
    }

    private func continueDrawerCloseAfterExternalSemanticChange() {
        // Some AppModel actions (for example branch/group creation) publish the
        // semantic close directly. If that happens while the opening remainder
        // is detached to the right panel, invalidate that exact driver before
        // it can complete at 1 and hand its sampled presentation back to the
        // root-owned close path.
        cancelDrawerSettleWork(releasingViewportFreeze: false)
        pendingDrawerCloseConversationID = nil
        setDrawerGestureActive(false)
        let currentProgress = drawerPresentationProgressTracker.resolved(
            fallback: detachedMainPanelProgress.progress ?? drawerDragProgress ?? 1
        )
        adoptDrawerPresentationProgressForRoot(currentProgress)
        VersionFlashTrace.record(
            "DRAWER_EXTERNAL_CLOSE_REJOIN"
                + " from=\(String(format: "%.5f", Double(currentProgress)))"
        )
        startDrawerSettleProgress(from: currentProgress, to: 0)
    }

    private func settleDrawer(open: Bool, playHaptic: Bool = true) {
        let fallbackProgress = drawerDragProgress ?? (sidebarIsPresented ? 1 : 0)
        cancelDrawerSettleWork(releasingViewportFreeze: false)
        pendingDrawerCloseConversationID = nil
        let currentProgress = drawerPresentationProgressTracker.resolved(
            fallback: fallbackProgress
        )
        adoptDrawerPresentationProgressForRoot(currentProgress)
        model.setDrawerStreamingTextDisplaySuspended(true)
        if PadSidebar.isEnabled && adaptiveSidebarIsWide {
            pinnedSidebarVisible = open
            startDrawerSettleProgress(from: currentProgress, to: open ? 1 : 0)
            setDrawerGestureActive(false)
        } else if open {
            // Transfer the chat scroll lock to the presented drawer before
            // releasing gesture ownership, avoiding an enable/disable round trip.
            model.setDrawerPresented(true)
            startDrawerSettleProgress(from: currentProgress, to: 1)
            // Acquire the settle lease before releasing the drag lease so
            // pending viewport work does not resume between the two phases.
            setDrawerGestureActive(false)
        } else {
            let sequence = startDrawerSettleProgress(from: currentProgress, to: 0)
            setDrawerGestureActive(false)
            drawerSettleTask = Task { @MainActor in
                // Give the 120 Hz spring one frame to commit before publishing
                // the semantic close. That state change invalidates both the
                // drawer and chat subtrees; keeping it out of the first settle
                // frame avoids stacking their work. A rapid reversal cancels
                // this task before the close is committed.
                try? await Task.sleep(for: .milliseconds(9))
                guard !Task.isCancelled,
                      !isDrawerGestureActive,
                      drawerSettleSequence == sequence else { return }
                model.setDrawerPresented(false, playHaptic: playHaptic)
                VersionFlashTrace.record(
                    "DRAWER_SEMANTIC_CLOSE"
                        + " seq=\(sequence)"
                        + " sampledProgress=\(String(format: "%.5f", Double(drawerDragProgress ?? 0)))"
                        + " semantic=\(model.isDrawerPresented)"
                )
                syncDrawerNativeScrollGate()
                drawerSettleTask = nil
            }
        }
    }

    private func dismissComposerKeyboardForDrawerOpening() {
        model.isComposerFocused = false
        UIApplication.shared.sendAction(
            #selector(UIResponder.resignFirstResponder),
            to: nil,
            from: nil,
            for: nil
        )
    }
}

private struct MainChatContainer: View, @preconcurrency Equatable {
    @Environment(AppModel.self) private var model
    let size: CGSize
    let safeAreaInsets: EdgeInsets
    let onOpenDrawer: () -> Void
    let isConversationDrawerClosePending: (UUID) -> Bool
    let onConversationContentReady: (UUID) -> Void

    static func == (lhs: MainChatContainer, rhs: MainChatContainer) -> Bool {
        lhs.size.width == rhs.size.width
            && lhs.size.height == rhs.size.height
            && lhs.safeAreaInsets.top == rhs.safeAreaInsets.top
            && lhs.safeAreaInsets.bottom == rhs.safeAreaInsets.bottom
            && lhs.safeAreaInsets.leading == rhs.safeAreaInsets.leading
            && lhs.safeAreaInsets.trailing == rhs.safeAreaInsets.trailing
    }

    var body: some View {
        ZStack {
            Color(uiColor: model.themeSurfaceUIColor)

            StableChatViewHost(
                safeAreaInsets: safeAreaInsets,
                onOpenDrawer: onOpenDrawer,
                isConversationDrawerClosePending: isConversationDrawerClosePending,
                onConversationContentReady: onConversationContentReady
            )
            .equatable()
        }
        .frame(width: size.width, height: size.height)
    }
}

private struct MainChatPanelChrome: ViewModifier {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.pixelLength) private var pixelLength
    let cornerRadius: CGFloat
    let configuration: DrawerLiveMainPanelConfiguration

    func body(content: Content) -> some View {
        let panelShape = UnevenRoundedRectangle(
            topLeadingRadius: cornerRadius,
            bottomLeadingRadius: cornerRadius,
            style: .continuous
        )
        let panel = content
            .contentShape(Rectangle())
            .overlay {
                DrawerPanelScrim(configuration: configuration, panelShape: panelShape)
                    .contentShape(Rectangle())
                    // The native touch shield owns closing the drawer.
                    .allowsHitTesting(false)
            }

        if PadSidebar.isEnabled {
            panel.overlay(alignment: .leading) {
                if configuration.isPinnedLayout && configuration.sidebarIsVisible && colorScheme == .dark {
                    Rectangle()
                        .fill(Color(uiColor: .separator))
                        .frame(width: pixelLength)
                        .ignoresSafeArea(.container, edges: .vertical)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
        } else {
            panel.clipShape(panelShape)
                .background {
                    DrawerPanelShadowLayer(
                        cornerRadius: cornerRadius,
                        driver: configuration.chromeDriver
                    )
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                }
        }
    }
}


private struct DrawerPanelScrim: View {
    @Environment(AppModel.self) private var model
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.pixelLength) private var pixelLength
    let configuration: DrawerLiveMainPanelConfiguration
    let panelShape: UnevenRoundedRectangle

    var body: some View {
        let progress = configuration.progress
        let isDarkDrawer = colorScheme == .dark && panelShape.cornerRadii.topLeading > 0
        let tint = isDarkDrawer ? Color(white: 0.18) : Color(uiColor: model.themeSurfaceUIColor)

        tint
            .opacity(0.38 * progress)
            .overlay {
                if isDarkDrawer {
                    panelShape.strokeBorder(
                        Color.white.opacity(0.22 * progress),
                        lineWidth: 2 * pixelLength
                    )
                }
            }
    }
}

/// This object owns only the native shadow decoration, not SwiftUI layers.
@MainActor
private final class DrawerPanelChromeDriver {
    private weak var shadow: DrawerPanelShadowBackingView?
    private var cornerRadius: CGFloat = 0
    private var progress: CGFloat = 0

    func update(progress: CGFloat) {
        self.progress = min(max(progress, 0), 1)
        shadow?.update(cornerRadius: cornerRadius, progress: self.progress)
    }

    func attachShadow(_ view: DrawerPanelShadowBackingView, cornerRadius: CGFloat) {
        shadow = view
        self.cornerRadius = cornerRadius
        view.update(cornerRadius: cornerRadius, progress: progress)
    }
}

/// Keeps the drawer shadow out of the long transcript's composited alpha tree.
/// Apple recommends an explicit CALayer.shadowPath so Core Animation can draw
/// the known panel outline without first rendering the entire subtree offscreen.
private struct DrawerPanelShadowLayer: UIViewRepresentable {
    let cornerRadius: CGFloat
    let driver: DrawerPanelChromeDriver

    func makeUIView(context: Context) -> DrawerPanelShadowBackingView {
        let view = DrawerPanelShadowBackingView()
        view.isUserInteractionEnabled = false
        return view
    }

    func updateUIView(_ uiView: DrawerPanelShadowBackingView, context: Context) {
        driver.attachShadow(uiView, cornerRadius: cornerRadius)
    }
}

private final class DrawerPanelShadowBackingView: UIView {
    private var panelCornerRadius: CGFloat = 0
    private var drawerProgress: CGFloat = 0
    private var shadowPathBounds: CGRect = .null
    private var shadowPathCornerRadius: CGFloat = -1
    private var shadowPathLayoutDirection: UIUserInterfaceLayoutDirection?

    override init(frame: CGRect) {
        super.init(frame: frame)
        isOpaque = false
        backgroundColor = .clear
        clipsToBounds = false
        layer.masksToBounds = false
        layer.shadowColor = UIColor.black.cgColor
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func update(cornerRadius: CGFloat, progress: CGFloat) {
        let clampedProgress = min(max(progress, 0), 1)
        guard panelCornerRadius != cornerRadius || drawerProgress != clampedProgress else { return }
        let cornerChanged = panelCornerRadius != cornerRadius
        panelCornerRadius = cornerRadius
        drawerProgress = clampedProgress
        applyShadowProperties()
        if cornerChanged {
            setNeedsLayout()
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        applyShadowProperties()
    }

    private func applyShadowProperties() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.shadowOpacity = Float(0.18 * drawerProgress)
        // Restore the accepted visual ramp instead of paying the full 26-point
        // blur footprint from the first drag sample, as build 4473 did.
        layer.shadowRadius = 26 * drawerProgress
        layer.shadowOffset = CGSize(width: -8 * drawerProgress, height: 0)
        if bounds.width > 0,
           bounds.height > 0,
           (shadowPathBounds != bounds
                || shadowPathCornerRadius != panelCornerRadius
                || shadowPathLayoutDirection != effectiveUserInterfaceLayoutDirection) {
            let roundedCorners: UIRectCorner = effectiveUserInterfaceLayoutDirection == .rightToLeft
                ? [.topRight, .bottomRight]
                : [.topLeft, .bottomLeft]
            layer.shadowPath = UIBezierPath(
                roundedRect: bounds,
                byRoundingCorners: roundedCorners,
                cornerRadii: CGSize(width: panelCornerRadius, height: panelCornerRadius)
            ).cgPath
            shadowPathBounds = bounds
            shadowPathCornerRadius = panelCornerRadius
            shadowPathLayoutDirection = effectiveUserInterfaceLayoutDirection
        } else if bounds.width <= 0 || bounds.height <= 0 {
            layer.shadowPath = nil
            shadowPathBounds = .null
            shadowPathCornerRadius = -1
            shadowPathLayoutDirection = nil
        }
        CATransaction.commit()
    }
}

/// A zero-duration animator avoids the stock sheet's deferred closing phase.
/// Only the outgoing tools sheet uses this delegate; system pickers keep theirs.
@MainActor
private final class ImmediateSheetDismissalTransition: NSObject,
    UIViewControllerTransitioningDelegate, UIViewControllerAnimatedTransitioning {
    static let shared = ImmediateSheetDismissalTransition()

    func animationController(forDismissed dismissed: UIViewController)
        -> (any UIViewControllerAnimatedTransitioning)? {
        self
    }

    func transitionDuration(using transitionContext: (any UIViewControllerContextTransitioning)?)
        -> TimeInterval {
        0
    }

    func animateTransition(using transitionContext: any UIViewControllerContextTransitioning) {
        transitionContext.completeTransition(!transitionContext.transitionWasCancelled)
    }
}

/// Dismisses only the sheet containing this anchor. Its native presenter owns
/// the teardown, so there is no hidden parent or delayed cleanup after a picker.
@MainActor
private final class ImmediateSheetDismissal {
    weak var anchor: UIViewController?

    func dismiss(completion: @escaping () -> Void) -> Bool {
        var current = anchor
        while let controller = current {
            if let presenter = controller.presentingViewController,
               presenter.presentedViewController === controller,
               !controller.isBeingDismissed {
                // UIKit can still animate the sheet's decoration during teardown.
                // Remove its isolated rendering now, and restore the container
                // after dismissal so a later presentation cannot inherit it.
                let container = controller.presentationController?.containerView
                let canHideContainer = container.map {
                    !($0 is UIWindow)
                        && presenter.viewIfLoaded?.isDescendant(of: $0) != true
                        && controller.presentedViewController == nil
                } ?? false
                let wasHidden = container?.isHidden ?? false
                if canHideContainer { container?.isHidden = true }
                let previousDelegate = controller.transitioningDelegate
                controller.transitioningDelegate = ImmediateSheetDismissalTransition.shared
                controller.dismiss(animated: true) {
                    controller.transitioningDelegate = previousDelegate
                    if canHideContainer { container?.isHidden = wasHidden }
                    completion()
                }
                return true
            }
            current = controller.parent
        }
        return false
    }
}

private struct ImmediateSheetDismissalAnchor: UIViewControllerRepresentable {
    let dismissal: ImmediateSheetDismissal

    func makeUIViewController(context: Context) -> UIViewController {
        let controller = UIViewController()
        controller.view.backgroundColor = .clear
        controller.view.isUserInteractionEnabled = false
        dismissal.anchor = controller
        return controller
    }

    func updateUIViewController(_ controller: UIViewController, context: Context) {
        dismissal.anchor = controller
    }
}

private struct ComposerPhotoPicker: UIViewControllerRepresentable {
    let onFinish: ([PHPickerResult]) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(onFinish: onFinish) }

    func makeUIViewController(context: Context) -> PHPickerViewController {
        var configuration = PHPickerConfiguration(photoLibrary: .shared())
        configuration.filter = .images
        configuration.selectionLimit = 10
        let picker = PHPickerViewController(configuration: configuration)
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ picker: PHPickerViewController, context: Context) {}

    final class Coordinator: NSObject, PHPickerViewControllerDelegate {
        let onFinish: ([PHPickerResult]) -> Void
        init(onFinish: @escaping ([PHPickerResult]) -> Void) { self.onFinish = onFinish }

        func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
            onFinish(results)
        }
    }
}

private struct BottomToolsPresentationModifier: ViewModifier {
    @Environment(AppModel.self) private var model
    @Bindable var toolsModel: BottomToolsModel
    @State private var pendingAttachmentAction: BottomToolAction?
    @State private var toolsDismissal = ImmediateSheetDismissal()
    @State private var isPhotosPickerPresented = false
    @State private var isCameraPresented = false
    @State private var isFileImporterPresented = false
    @State private var photoSelection: [PHPickerResult] = []
    @State private var attachmentDestinationConversationID: UUID?

    func body(content: Content) -> some View {
        @Bindable var model = model
        content
            // Prevent another tools request while handing off to a system picker.
            .allowsHitTesting(
                pendingAttachmentAction == nil
                    && !isPhotosPickerPresented
                    && !isCameraPresented
                    && !isFileImporterPresented
            )
            .sheet(
                isPresented: $model.isBottomToolsPresented,
                onDismiss: presentPendingAttachmentPicker
            ) {
                BottomToolsSheet(
                    model: toolsModel,
                    onInstructionToggle: model.toggleInstructionActive,
                    onWorldBookToggle: model.toggleWorldBookActive,
                    onAction: handleAction
                )
                .background(ImmediateSheetDismissalAnchor(dismissal: toolsDismissal))
            }
            // The chat owns these presenters, so no tools sheet needs to stay
            // alive underneath a system picker or dismiss after it returns.
            .sheet(isPresented: $isPhotosPickerPresented, onDismiss: importSelectedPhotos) {
                ComposerPhotoPicker { results in
                    photoSelection = results
                    isPhotosPickerPresented = false
                }
                .ignoresSafeArea()
            }
            .fullScreenCover(isPresented: $isCameraPresented) {
                CameraPicker { image in
                    let conversationID = attachmentDestinationConversationID
                        ?? model.selectedConversationID
                    model.addPendingImage(image, for: conversationID)
                    attachmentDestinationConversationID = nil
                }
                .ignoresSafeArea()
            }
            .fileImporter(
                isPresented: $isFileImporterPresented,
                allowedContentTypes: [.item],
                allowsMultipleSelection: true,
                onCompletion: { result in
                    let conversationID = attachmentDestinationConversationID
                        ?? model.selectedConversationID
                    attachmentDestinationConversationID = nil
                    if case .success(let urls) = result {
                        model.addPendingFiles(urls, for: conversationID)
                    }
                },
                onCancellation: { attachmentDestinationConversationID = nil }
            )
    }

    private func importSelectedPhotos() {
        let items = photoSelection
        let conversationID = attachmentDestinationConversationID
        photoSelection = []
        attachmentDestinationConversationID = nil
        guard let conversationID, !items.isEmpty else { return }

        // The system sheet has closed. Publish the strip while the chat is visible,
        // then fill its placeholders in selection order.
        let ids = model.beginPendingImages(count: items.count, for: conversationID)
        Task { @MainActor in
            for (item, id) in zip(items, ids) {
                guard model.canPreparePendingImage(id, for: conversationID) else { continue }
                let data: Data? = await withCheckedContinuation { continuation in
                    _ = item.itemProvider.loadTransferable(type: Data.self) { result in
                        continuation.resume(returning: try? result.get())
                    }
                }
                if let data {
                    await model.preparePendingImage(data, id: id, for: conversationID)
                } else {
                    model.finishPendingImageFailure(id, for: conversationID)
                }
            }
        }
    }

    private func handleAction(_ action: BottomToolAction) {
        switch action {
        case .camera, .photos, .uploadFile:
            guard pendingAttachmentAction == nil,
                  !isPhotosPickerPresented, !isCameraPresented,
                  !isFileImporterPresented else { return }
            attachmentDestinationConversationID = model.selectedConversationID
            pendingAttachmentAction = action
            let finishDismissal = {
                var transaction = Transaction()
                transaction.disablesAnimations = true
                withTransaction(transaction) {
                    model.isBottomToolsPresented = false
                }
            }
            if !toolsDismissal.dismiss(completion: finishDismissal) {
                finishDismissal()
            }
        default:
            model.routeBottomToolAction(action)
        }
    }

    private func presentPendingAttachmentPicker() {
        guard let action = pendingAttachmentAction else { return }
        // Only the old tools menu skips its exit animation. Give the new
        // system picker a fresh transaction so its native animation remains.
        withTransaction(Transaction(animation: .default)) {
            pendingAttachmentAction = nil
            switch action {
            case .camera:
                isCameraPresented = true
            case .photos:
                isPhotosPickerPresented = true
            case .uploadFile:
                isFileImporterPresented = true
            default:
                break
            }
        }
    }
}

private struct StableChatViewHost: View, @preconcurrency Equatable {
    let safeAreaInsets: EdgeInsets
    let onOpenDrawer: () -> Void
    let isConversationDrawerClosePending: (UUID) -> Bool
    let onConversationContentReady: (UUID) -> Void

    static func == (lhs: StableChatViewHost, rhs: StableChatViewHost) -> Bool {
        lhs.safeAreaInsets.top == rhs.safeAreaInsets.top
            && lhs.safeAreaInsets.bottom == rhs.safeAreaInsets.bottom
            && lhs.safeAreaInsets.leading == rhs.safeAreaInsets.leading
            && lhs.safeAreaInsets.trailing == rhs.safeAreaInsets.trailing
    }

    @ViewBuilder
    var body: some View {
        if #available(iOS 26.0, *) {
            ChatView(
                topSafeAreaInset: safeAreaInsets.top,
                onOpenDrawer: onOpenDrawer,
                isConversationDrawerClosePending: isConversationDrawerClosePending,
                onConversationContentReady: onConversationContentReady
            )
            .padding(.bottom, safeAreaInsets.bottom)
            .padding(.leading, safeAreaInsets.leading)
            .padding(.trailing, safeAreaInsets.trailing)
        } else {
            ChatView(
                topSafeAreaInset: safeAreaInsets.top,
                onOpenDrawer: onOpenDrawer,
                isConversationDrawerClosePending: isConversationDrawerClosePending,
                onConversationContentReady: onConversationContentReady
            )
            .padding(.top, safeAreaInsets.top)
            .padding(.bottom, safeAreaInsets.bottom)
            .padding(.leading, safeAreaInsets.leading)
            .padding(.trailing, safeAreaInsets.trailing)
        }
    }
}

/// Owns the drawer semantic dependency outside `ChatView.body`. The callback
/// still performs the established navigation/keyboard cleanup, but an idle
/// semantic flip no longer makes the long transcript observe the model value.
private struct ChatDrawerPresentationObserver: View {
    @Environment(AppModel.self) private var model
    let onChange: (Bool) -> Void

    var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            .onChange(of: model.isDrawerPresented) { _, isPresented in
                onChange(isPresented)
            }
    }
}

/// Keeps the drawer-only visibility input in the navigation panel leaf. The
/// rest of `ChatView` continues to own message/navigation state, while a plain
/// drawer open or close updates only this lightweight modifier.
private struct DrawerAwareMessageNavigationPanelVisibility: ViewModifier {
    @Environment(AppModel.self) private var model
    let baseVisibility: @MainActor () -> Bool
    let onHidden: () -> Void

    func body(content: Content) -> some View {
        let isVisible = baseVisibility() && !model.isDrawerPresented
        content
            .opacity(isVisible ? 1 : 0)
            .offset(x: isVisible ? 0 : 18)
            .allowsHitTesting(isVisible)
            .accessibilityHidden(!isVisible)
            .animation(.smooth(duration: 0.24), value: isVisible)
            .onChange(of: isVisible) { _, isVisible in
                guard !isVisible else { return }
                onHidden()
            }
    }
}

/// The simple navigation control owns its drawer dependency, including the
/// animation value, so a semantic drawer change does not invalidate ChatView.
private struct DrawerAwareQuickReturnToBottom: View {
    @Environment(AppModel.self) private var model
    let baseVisible: Bool
    let composerGeometry: ComposerGeometryState
    let onReturnToBottom: () -> Void

    var body: some View {
        let isVisible = baseVisible && !model.isDrawerPresented
        Group {
            if isVisible {
                QuickReturnToBottomButton(action: onReturnToBottom)
                    .modifier(ComposerOverlayPadding(geometry: composerGeometry, additional: 8))
                    .transition(
                        .asymmetric(
                            insertion: .opacity
                                .combined(with: .scale(scale: 0.86))
                                .combined(with: .offset(y: 8)),
                            removal: .opacity
                                .combined(with: .scale(scale: 0.92))
                                .combined(with: .offset(y: 4))
                        )
                    )
            }
        }
        .animation(
            .snappy(duration: 0.22, extraBounce: 0.05),
            value: isVisible
        )
    }
}

/// Changes only the presentation of an existing transcript. The animator owns
/// its frames; conversation readiness, scroll identity and layout stay intact.
private struct ConversationSwitchFadeModifier: ViewModifier {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let conversationID: UUID

    func body(content: Content) -> some View {
        content.keyframeAnimator(initialValue: 1.0, trigger: conversationID) { content, opacity in
            content.opacity(reduceMotion ? 1 : opacity)
        } keyframes: { currentOpacity in
            // A new trigger replaces the active animation. Continue an
            // interrupted reveal instead of dimming again on every rapid tap.
            // Initial appearance is already opaque; only ID changes animate.
            MoveKeyframe(reduceMotion ? 1 : (currentOpacity < 1 ? max(0.25, currentOpacity) : 0.25))
            LinearKeyframe(1, duration: reduceMotion ? 0 : 0.10)
        }
    }
}

/// Input geometry changes have their own observation scope. Message content
/// remains owned by ChatView and does not depend on these changing heights.
@MainActor @Observable private final class ComposerGeometryState {
    @ObservationIgnored var lastMeasurement: ComposerShellMeasurement?
    var shellHeight: CGFloat = 110
    var inputHeight: (identity: ComposerInputIdentity, height: CGFloat)?
    var inputEdit: ComposerInputHeightEdit?
}

private struct ComposerGeometryInput: View {
    let geometry: ComposerGeometryState
    let onEditorFocus: (ComposerInputTextView) -> Void
    let onInputHeightChange: (CGFloat) -> Void
    let onShellHeightChange: (CGFloat) -> Void
    let onMeasuredHeight: (ComposerShellMeasurement, Bool) -> Void

    var body: some View {
        ComposerView(
            inputHeight: ComposerInputHeightAccess(
                get: { geometry.inputHeight },
                set: { value, lifts in
                    // Keep the edit attached to its concrete height target.
                    // An unrelated SwiftUI transaction can arrive before the
                    // viewport lays out without erasing this edit's identity.
                    if lifts, let value, let previous = geometry.inputHeight,
                       value.identity == previous.identity {
                        geometry.inputEdit = ComposerInputHeightEdit(
                            targetShellHeight: geometry.shellHeight + value.height - previous.height)
                    } else {
                        geometry.inputEdit = nil
                    }
                    geometry.inputHeight = value
                }
            ),
            onEditorFocus: onEditorFocus,
            onInputHeightChange: onInputHeightChange,
            onShellHeightChange: onShellHeightChange,
            onMeasuredHeight: onMeasuredHeight
        )
    }
}

private struct ComposerGeometryPresentation: ViewModifier {
    let geometry: ComposerGeometryState
    let additionalMessageClearance: CGFloat

    func body(content: Content) -> some View {
        content.modifier(ComposerShellGeometry(
            identity: geometry.inputHeight?.identity,
            shellHeight: geometry.shellHeight,
            targetShellHeight: geometry.shellHeight,
            additionalMessageClearance: additionalMessageClearance,
            inputEdit: geometry.inputEdit
        ))
    }
}

private struct ComposerOverlayPadding: ViewModifier {
    let geometry: ComposerGeometryState
    var additional: CGFloat = 0

    func body(content: Content) -> some View {
        content.padding(.bottom,
            ComposerHeightPresentation.bottomClearance(for: geometry.shellHeight) + additional)
    }
}

/// Gesture bookkeeping is consumed by event handlers and the small navigation
/// and follow-position leaves, rather than publishing a new message hierarchy.
@MainActor @Observable
private final class ChatScrollInteractionState {
    var showTransientNavigation = false
    var isUserScrollActive = false
    var autoFollowEngaged = true
}

private struct ChatView: View {
    @Environment(\.usesOuterDisplaySidebarButton) private var usesOuterDisplaySidebarButton
    @Environment(ChatLayoutMetrics.self) private var layoutMetrics
    @Environment(AppModel.self) private var model
    @Environment(\.usesSystemChatNavigation) private var usesSystemChatNavigation
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.locale) private var nativeTranscriptLocale
    @Environment(\.dynamicTypeSize) private var nativeTranscriptDynamicTypeSize
    @Environment(\.layoutDirection) private var nativeTranscriptLayoutDirection
    @State private var nativeTranscriptPresentationCache = NativeChatPresentationCache()
    @State private var citationPreparationCache = MessageCitationPreparationCache()
    @State private var nativeTranscriptDriver = NativeChatScrollDriver()
    @State private var nativeTranscriptRegistration = ChatScrollViewRegistration()
    @State private var nativeTranscriptGeometry = NativeTranscriptGeometryRelay()
    @State private var scrollInteraction = ChatScrollInteractionState()
    let topSafeAreaInset: CGFloat
    let onOpenDrawer: () -> Void
    let isConversationDrawerClosePending: (UUID) -> Bool
    let onConversationContentReady: (UUID) -> Void
    @State private var userScrollIdleTask: Task<Void, Never>?
    @State private var streamingTailRecoveryTask: Task<Void, Never>?
    @State private var userMessageSendPositionTask: Task<Void, Never>?
    @State private var activeUserMessageSendPositionRequestID: UUID?
    @State private var activeUserMessageSendPositionTaskID: UUID?
    @State private var conversationReturnTask: Task<Void, Never>?
    @State private var navigationHideTask: Task<Void, Never>?
    @State private var navigationScrollTask: Task<Void, Never>?
    private var showTransientNavigation: Bool {
        get { scrollInteraction.showTransientNavigation }
        nonmutating set { scrollInteraction.showTransientNavigation = newValue }
    }
    @State private var navigationRequestSequence = 0
    @State private var navigationRequest: MessageNavigationRequest?
    @State private var pendingNavigationRequest: MessageNavigationRequest?
    @State private var messageReplacementLayoutSessionID: ChatViewportSessionID?
    @State private var pendingNavigationPromotionTask: Task<Void, Never>?
    @State private var sendPositionNativeReleaseRequest:
        SendPositionNativeReleaseID?
    @State private var acknowledgedSendPositionNativeRelease:
        SendPositionNativeReleaseID?
    @State private var messageTargetNavigationTask: Task<Void, Never>?
    @State private var messageTargetCoordinatorRequestID: UUID?
    @State private var nativeReleasedMessageTargetRequestID: UUID?
    @State private var landedMessageTargetRequest: MessageTargetNavigationRequest?
    @State private var concreteFavoriteTargetMessageID: UUID?
    @State private var chatScrollViewBox = WeakChatScrollViewBox()
    @State private var composerKeyboardMotionSource = ComposerKeyboardMotionSource()
    @State private var messageViewportTransitionCoordinator =
        MessageViewportTransitionCoordinator()
    @State private var activatedCoveredMessageTargetRequestID: UUID?
    // Navigation and an active send read current geometry when needed. Keep
    // per-scroll frames out of ChatView's persistent State dependencies after
    // the send has finished, so editing does not rebuild all message hosts.
    private var messageFrames: [UUID: CGRect] {
        get { nativeTranscriptGeometry.acceptedMessageFrames }
        nonmutating set { nativeTranscriptGeometry.acceptedMessageFrames = newValue }
    }
    @State private var messageFramesAnchorID: ConversationBottomAnchorID?
    @State private var messageFramesLayoutRequestID: UUID?
    @State private var messageFrameGeneration: UInt64 = 0
    @State private var automaticReasoningExpandedCheckpoint:
        AutomaticReasoningExpandedCheckpoint?
    @State private var automaticReasoningCollapseAuthorization:
        AutomaticReasoningCollapseAuthorization?
    @State private var automaticReasoningCollapseAuthorizationGeneration:
        UInt64 = 0
    @State private var automaticReasoningCollapseAuthorizationDeadline:
        Date?
    @State private var automaticReasoningCollapseAuthorizationSampleCount = 0
    @State private var automaticReasoningCollapseAuthorizationWatchdogTask:
        Task<Void, Never>?
    @State private var manualStreamingReasoningCollapseSuppression:
        ManualStreamingReasoningCollapseKey?
    @State private var automaticReasoningCollapseOwnerGeneration: UInt64 = 0
    @State private var automaticReasoningCollapseOwnerLifecycle: UInt64 = 0
    @State private var automaticReasoningCollapseOwner:
        AutomaticReasoningCollapseOwner?
    @State private var automaticReasoningCollapseRearmRequest:
        AutomaticReasoningCollapseRearmRequest?
    @State private var automaticReasoningCollapseOwnerWatchdogTask:
        Task<Void, Never>?
    @State private var chatSurfaceHeight: CGFloat = 0
    @State private var scrollViewportFrame: CGRect = .zero
    @State private var lastKnownNearBottom = true
    // Keep the native geometry result separate from the transient "user is
    // dragging" state.  A drag can temporarily suppress auto-follow without
    // changing this measured fact.
    @State private var lastMeasuredNearBottom = true
    @State private var lastMeasuredAtBottom = true
    @State private var navigationAnchorMessageID: UUID?
    private var isUserScrollActive: Bool {
        get { scrollInteraction.isUserScrollActive }
        nonmutating set { scrollInteraction.isUserScrollActive = newValue }
    }
    private var autoFollowEngaged: Bool {
        get { scrollInteraction.autoFollowEngaged }
        nonmutating set { scrollInteraction.autoFollowEngaged = newValue }
    }
    @State private var offscreenStreamingDisplayState =
        OffscreenStreamingDisplayState()
    @State private var composerGeometry = ComposerGeometryState()
    private var composerHeight: CGFloat {
        get { composerGeometry.shellHeight }
        nonmutating set { composerGeometry.shellHeight = newValue }
    }
    @State private var isQuickReturnToBottomVisible = false
    @State private var nativeBottomEdgeRearmRequest = 0
    @State private var nativeSendExactBottomHandoffRequest = 0
    @State private var nativeConversationContentReadyAnchorID: ConversationBottomAnchorID?
    @State private var latestConversationBottomAnchorFrame: ConversationBottomAnchorFrame?
    @State private var keyboardViewportPinRequest = 0
    @State private var keyboardViewportPinTask: Task<Void, Never>?
    @State private var pendingKeyboardViewportPin: PendingKeyboardViewportPin?
    @State private var keyboardViewportPinGeneration = 0
    @State private var keyboardNativeSettleTask: Task<Void, Never>?
    @State private var keyboardNativeSettleGeneration = 0
    @State private var keyboardViewportPinAllowsUnfocused = false
    @State private var keyboardBottomFollowIntent = false
    @State private var pendingKeyboardDismissalDeadline: Date?
    @State private var isKeyboardDismissalTransition = false
    @State private var isKeyboardDismissalGeometryRecoveryActive = false
    @State private var keyboardDismissalViewportPinRequest: Int?
    @State private var keyboardDismissalAnimationDuration: TimeInterval?
    @State private var keyboardDismissalTransitionGeneration = 0
    @State private var isComposerKeyboardPresented = false
    @State private var keyboardUnifiedSendHandoff: KeyboardUnifiedSendHandoff?
    @State private var keyboardScrollActivityIgnoreUntil = Date.distantPast
    @State private var positioningConversationID: UUID?
    @State private var newConversationFirstMessageID: UUID?
    @State private var newConversationFollowSuppressionID: UUID?
    @State private var scrollDragIsVertical: Bool?
    @State private var isVerticalScrollGestureActive = false
    @State private var isNativeVerticalScrollMotionArmed = false
    @State private var isNativeScrollPhaseActive = false
    @State private var streamingFollowTouchPauseAnchorID:
        ConversationBottomAnchorID?
    @State private var reactionPicker: MessageReactionPickerPresentation?
    @State private var reactionMoreMenu: MessageReactionPickerPresentation?
    @State private var reactionMoreMenuAnchor = NativeMessageMenuAnchor()
    @State private var messageSheetPresentation: MessageSheetPresentation?
    @State private var compressionSummaryItem: CompressionSummaryItem?
    @State private var messageDeletionConfirmation: MessageDeletionConfirmation?
    @State private var directEditDraft: MessageEditDraft?
    @State private var regenerationConfirmationMessage: ChatMessage?
    @State private var messageReplacementLandingTask: Task<Void, Never>?
    @State private var messageReplacementRequest: MessageReplacementViewportRequest?
    @State private var codeDisclosureStore = CodeDisclosureStore()

    #if DEBUG
    private var isNavigationStressPreview: Bool {
        let arguments = ProcessInfo.processInfo.arguments
        return arguments.contains("-previewNavigationStress")
            || arguments.contains("-diagnoseNavigationStress")
    }

    private func navigationStressLog(_ message: @autoclosure () -> String) {
        guard isNavigationStressPreview else { return }
        NSLog("[navigation-stress] %@", message())
    }
    #endif

    private var chatBottomTraceState: String {
        "conv=\(ChatBottomTrace.shortID(model.selectedConversationID))"
            + " req=\(model.conversationBottomReturnRequest)"
            + " focus=\(model.isComposerFocused)"
            + " user=\(isUserScrollActive)"
            + " gesture=\(isVerticalScrollGestureActive)"
            + " armed=\(isNativeVerticalScrollMotionArmed)"
            + " phaseActive=\(isNativeScrollPhaseActive)"
            + " at=\(lastMeasuredAtBottom)"
            + " near=\(lastMeasuredNearBottom)"
            + " knownNear=\(lastKnownNearBottom)"
            + " auto=\(autoFollowEngaged)"
            + " intent=\(keyboardBottomFollowIntent)"
            + " pending=\(ChatBottomTrace.remaining(until: pendingKeyboardDismissalDeadline))"
            + " transition=\(isKeyboardDismissalTransition)"
            + " dismissalGeometry=\(isKeyboardDismissalGeometryRecoveryActive)"
            + " dismissReq=\(keyboardDismissalViewportPinRequest?.description ?? "nil")"
            + " ignore=\(ChatBottomTrace.remaining(until: keyboardScrollActivityIgnoreUntil))"
            + " keyboardTask=\(keyboardViewportPinTask != nil)"
            + " settleTask=\(keyboardNativeSettleTask != nil)"
            + " streamTask=\(streamingTailRecoveryTask != nil)"
            + " sendTask=\(userMessageSendPositionTask != nil)"
            + " sendReq=\(model.pendingUserMessageSendPositionRequest.map { ChatBottomTrace.shortID($0.id) } ?? "nil")"
            + " sendGate=\(model.sendPresentationGate.map { ChatBottomTrace.shortID($0.requestID) } ?? "nil")"
            + " unifiedSend=\(keyboardUnifiedSendHandoff.map { ChatBottomTrace.shortID($0.requestID) } ?? "nil")"
            + " keyboardPresented=\(isComposerKeyboardPresented)"
            + " returnTask=\(conversationReturnTask != nil)"
            + " navigationTask=\(navigationScrollTask != nil)"
            + " collapseOwner=\(automaticReasoningCollapseOwner?.id.generation.description ?? "nil")"
            + " collapseLifecycle=\(automaticReasoningCollapseOwnerLifecycle)"
            + " collapseRearm=\(automaticReasoningCollapseRearmRequest?.ownerID.generation.description ?? "nil")"
            + " pendingOpen=\(pendingKeyboardViewportPin?.generation.description ?? "nil")"
            + " edgeReq=\(nativeBottomEdgeRearmRequest)"
            + " sendHandoffReq=\(nativeSendExactBottomHandoffRequest)"
            + " keyboardReq=\(keyboardViewportPinRequest)"
            + " viewportH=\(String(format: "%.1f", nativeViewportHeight))"
            + " surfaceH=\(String(format: "%.1f", chatSurfaceHeight))"
            + " viewportMinY=\(String(format: "%.1f", scrollViewportFrame.minY))"
            + " viewportMaxY=\(String(format: "%.1f", scrollViewportFrame.maxY))"
            + " composerH=\(String(format: "%.1f", composerHeight))"
            + chatBottomUIKitTrace
    }

    private var chatBottomUIKitTrace: String {
        guard ChatBottomTrace.enabled else { return "" }
        guard let scrollView = chatScrollViewBox.scrollView else { return " uikit=nil" }
        let minimumOffsetY = -scrollView.adjustedContentInset.top
        let bottomOffsetY = max(
            minimumOffsetY,
            scrollView.contentSize.height
                - scrollView.bounds.height
                + scrollView.adjustedContentInset.bottom
        )
        let distance = bottomOffsetY - scrollView.contentOffset.y
        return " boundsH=\(String(format: "%.1f", scrollView.bounds.height))"
            + " offsetY=\(String(format: "%.1f", scrollView.contentOffset.y))"
            + " contentH=\(String(format: "%.1f", scrollView.contentSize.height))"
            + " insetT=\(String(format: "%.1f", scrollView.adjustedContentInset.top))"
            + " insetB=\(String(format: "%.1f", scrollView.adjustedContentInset.bottom))"
            + " bottomY=\(String(format: "%.1f", bottomOffsetY))"
            + " distance=\(String(format: "%.1f", distance))"
            + " tracking=\(scrollView.isTracking)"
            + " dragging=\(scrollView.isDragging)"
            + " decelerating=\(scrollView.isDecelerating)"
    }

    private func traceScrollCommand(
        source: String,
        target: String,
        animation: String
    ) {
        ChatBottomTrace.log(
            "SCROLL_COMMAND source=\(source) target=\(target) animation=\(animation) "
                + chatBottomTraceState
        )
    }

    private func keyboardNotificationTrace(_ notification: Notification) -> String {
        let userInfo = notification.userInfo
        let beginFrame = userInfo?[UIResponder.keyboardFrameBeginUserInfoKey] as? CGRect ?? .zero
        let endFrame = userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect ?? .zero
        let duration = (userInfo?[UIResponder.keyboardAnimationDurationUserInfoKey] as? NSNumber)?.doubleValue ?? -1
        let curve = (userInfo?[UIResponder.keyboardAnimationCurveUserInfoKey] as? NSNumber)?.intValue ?? -1
        return "beginY=\(String(format: "%.1f", beginFrame.minY))"
            + " endY=\(String(format: "%.1f", endFrame.minY))"
            + " beginH=\(String(format: "%.1f", beginFrame.height))"
            + " endH=\(String(format: "%.1f", endFrame.height))"
            + " duration=\(String(format: "%.3f", duration))"
            + " curve=\(curve)"
    }

    private func userBubbleSendAnimationRequest(
        for message: ChatMessage
    ) -> UserBubbleSendAnimationRequest? {
        guard message.role == .user,
              let request = model.pendingUserBubbleSendAnimation,
              request.conversationID == model.selectedConversationID,
              request.messageID == message.id,
              request.expiresAt > Date()
        else { return nil }
        return request
    }

    private func messageContentMutationBridge(
        for message: ChatMessage
    ) -> MessageContentMutationBridge {
        MessageContentMutationBridge(
            conversationID: message.conversationID,
            messageID: message.id,
            state: { scope, blockID in
                codeDisclosureStore.state(for: scope, blockID: blockID)
            },
            request: { change in beginCodeDisclosure(change) }
        )
    }

    private func conversationMessageRow(
        _ message: ChatMessage,
        citationSources: [MessageCitationSource],
        continuesUserBatch: Bool,
        hasFollowingUserBatch: Bool,
        isGroupConversation: Bool,
        bottomAnchorID: ConversationBottomAnchorID,
        isConversationTail: Bool,
        userSendAnimationRequest: UserBubbleSendAnimationRequest?,
        userSendAnimationEnabled: Bool
    ) -> some View {
        let versionFlashContext: VersionFlashTextContext?
        if VersionFlashTrace.isEnabled,
           message.id == bottomAnchorID.messageIDs.last {
            versionFlashContext = VersionFlashTextContext(
                conversationID: bottomAnchorID.positionRequest.conversationID,
                request: bottomAnchorID.positionRequest.request,
                messageID: message.id,
                version: message.version,
                versionGroupKey: message.versionGroupKey,
                isTail: true
            )
        } else {
            versionFlashContext = nil
        }
        return MessageRow(
            layoutMetrics: layoutMetrics,
            message: message,
            isConversationTail: isConversationTail,
            continuesUserBatch: continuesUserBatch,
            hasFollowingUserBatch: hasFollowingUserBatch,
            citationSources: citationSources,
            isGroupMessage: isGroupConversation,
            versionFlashContext: versionFlashContext,
            allowsTextSelection: true,
            contentMutationBridge: messageContentMutationBridge(for: message),
            userSendAnimationRequest: userSendAnimationRequest,
            userSendAnimationEnabled: userSendAnimationEnabled,
            onUserSendAnimationStarted: { requestID in
                model.consumeUserBubbleSendAnimation(requestID)
            },
            onReaction: { message, location in
                dismissKeyboard()
                model.performCardHaptic()
                reactionMoreMenu = nil
                reactionPicker = MessageReactionPickerPresentation(
                    messageID: message.id,
                    globalLocation: location
                )
            },
            onUserReaction: { message, reaction in
                model.setMessageUserReaction(message.id, reaction: reaction)
            },
            onMenuAction: { message, action in
                performMessageMenuAction(action, for: message)
            },
            onEdit: { message in
                if message.isPendingUserSend == true { model.pauseUserBatch(for: message.conversationID) }
                dismissKeyboard()
                directEditDraft = model.beginMessageEdit(message)
                messageSheetPresentation = MessageSheetPresentation(
                    message: message,
                    kind: .edit
                )
            },
            onRegenerate: { message in
                dismissKeyboard()
                requestRegeneration(for: message)
            },
            onStreamingReasoningCollapseChanged: {
                messageID,
                segmentID,
                isCollapsed in
                updateManualStreamingReasoningCollapse(
                    messageID: messageID,
                    segmentID: segmentID,
                    isCollapsed: isCollapsed
                )
            },
            onSelectVersion: { oldMessage, newMessage in
                beginVersionReplacement(from: oldMessage, to: newMessage)
            }
        )
        .id(message.id)
        .background(Self.nativeMessageGeometry(id: message.id))
    }

    // SwiftUI may evaluate GeometryReader on its asynchronous renderer. This
    // pure preference producer captures only an immutable ID, never ChatView's
    // main-actor state; its existing consumer still applies current-host checks.
    nonisolated private static func nativeMessageGeometry(id: UUID) -> some View {
        GeometryReader { proxy in
            Color.clear.preference(
                key: NativeChatRowFramePreferenceKey.self,
                value: [id: proxy.frame(in: .named("native-chat-row"))]
            )
        }
    }

    private var contextDivider: some View {
        let id = model.selectedConversationID
        return ContextBoundaryDivider(compressed: model.selectedConversation?.compressedContextText != nil) {
            guard model.messageSelection == nil, DrawerInlineActionTapGate.allowsAction,
                  !model.isDrawerPresented,
                  model.selectedConversationID == id,
                  let text = model.selectedConversation?.compressedContextText else { return }
            dismissKeyboard()
            compressionSummaryItem = CompressionSummaryItem(id: id, text: text)
        }
    }

    private func conversationMessageHost(
        _ host: ConversationMessageHost,
        selection: ChatMessageSelection?,
        isGroupConversation: Bool,
        visibleTruncateIndex: Int,
        bottomAnchorID: ConversationBottomAnchorID,
        isConversationTail: Bool,
        userSendAnimationRequest: UserBubbleSendAnimationRequest?,
        userSendAnimationEnabled: Bool
    ) -> some View {
        VStack(spacing: 30) {
            if host.index == visibleTruncateIndex {
                contextDivider
            }
            conversationMessageRow(
                host.message,
                citationSources: host.citationSources,
                continuesUserBatch: host.continuesUserBatch,
                hasFollowingUserBatch: host.hasFollowingUserBatch && host.index + 1 != visibleTruncateIndex,
                isGroupConversation: isGroupConversation,
                bottomAnchorID: bottomAnchorID,
                isConversationTail: isConversationTail,
                userSendAnimationRequest: userSendAnimationRequest,
                userSendAnimationEnabled: userSendAnimationEnabled
            )
            .modifier(MessageSelectionRow(selection: selection, message: host.message))
        }
        // Reserve the immutable waiting row in the same revision as the user
        // message. Its indicator waits for send arrival without changing this
        // geometry; the existing gate still controls provider text publication.
        .allowsHitTesting(!host.isSendPresentationReservation)
        .accessibilityHidden(host.isSendPresentationReservation)
        .environment(\.messageInlineActionAdmission, MessageInlineActionAdmission {
            guard bottomAnchorID.positionRequest == currentConversationPositionRequest else { return false }
            // Read focus and the real keyboard lifecycle when the action fires.
            // A dismissal tap must not also regenerate/copy/edit a message,
            // keyboardDidHide can arrive before the existing native viewport
            // motion ends. Keep that same owner's remaining movement protected.
            // Keep this out of row revisions and layout invalidation.
            guard model.isComposerFocused || isComposerKeyboardPresented
                || nativeTranscriptDriver.externalViewportMotion else { return true }
            dismissKeyboard()
            return false
        })
    }

    private func nativeTranscriptDebugWindow(start: Int, end: Int, total: Int) -> NativeChatDebugWindow? {
        #if DEBUG
        guard NativeReadingFixtures.requestedName != nil else { return nil }
        return NativeChatDebugWindow(start: start, end: end, total: total)
        #else
        return nil
        #endif
    }

    private func nativeTranscript(
        _ hosts: [ConversationMessageHost],
        isGroupConversation: Bool,
        visibleMessageCount: Int,
        bottomAnchorID: ConversationBottomAnchorID,
        scrollProxy: ChatTranscriptProxy
    ) -> some View {
        let dividerIndex = model.selectedContextDividerIndex - model.messageWindowStartIndex
        let compressed = dividerIndex >= 0 && model.selectedConversation?.compressedContextText != nil
        // Every row belongs to this same window publication. Resolve its tail
        // once rather than repeating the message projection for each row.
        let hasLaterMessages = model.hasLaterMessages
        let publicationID = NativeChatPublicationID(
            anchorID: bottomAnchorID,
            layoutRequestID: activeCodeLayoutRequestID
        )
        // The deferred builder and its revision describe the same publication.
        // In particular, do not re-read an expiring send request at first layout.
        let rowModel = model
        let rowPreferences = model.preferences
        let rowFontPostScriptName = rowPreferences.appFontPostScriptName
        let rowSendAnimationEnabled = rowPreferences.userBubbleSendAnimationEnabled
        let rowLocale = nativeTranscriptLocale
        let rowColorScheme = colorScheme
        let rowDynamicTypeSize = nativeTranscriptDynamicTypeSize
        let rowLayoutDirection = nativeTranscriptLayoutDirection
        let rowActionColor = Color(uiColor: model.themeActionUIColor)
        let rowSwitchColor = Color(uiColor: model.themeSwitchUIColor)
        let rowSpacing = conversationMessageSpacing
        let isCompressing = model.isCompressingContext
        let presentationSnapshot = NativeChatPresentationRevision(
            preferences: rowPreferences, locale: rowLocale,
            colorScheme: rowColorScheme, dynamicTypeSize: rowDynamicTypeSize,
            layoutDirection: rowLayoutDirection
        )
        let presentation = nativeTranscriptPresentationCache.token(for: presentationSnapshot)
        let canSlice = MarkdownViewportSlices.enabled && !isGroupConversation
            && rowPreferences.enableAssistantMarkdown
            && rowPreferences.assistantChatBubbleStyle.usesWideTextLayout(opacity: rowPreferences.assistantChatBubbleOpacity)
        let selection = model.messageSelection
        let entries = hosts.flatMap { host -> [(ConversationMessageHost, MarkdownViewportSlice?)] in
            if canSlice, let slices = MarkdownViewportSlices.shared.pieces(
                for: host.message, preferences: rowPreferences
            ) {
                return slices.map { (host, $0) }
            }
            return [(host, nil)]
        }
        var rows = entries.map { host, piece in
            // The waiting assistant already owns the final-row spacing. Use the
            // same value for rendering and measurement-cache invalidation.
            let isConversationTail = !hasLaterMessages && (
                host.isSendPresentationReservation
                    || host.message.id == bottomAnchorID.messageIDs.last
            )
            let sendAnimation = userBubbleSendAnimationRequest(for: host.message)
            return NativeChatRow(
                id: piece?.id ?? host.message.id, markdownSlice: piece,
                revision: AnyHashable(NativeChatRowRevision(
                    selectionSession: selection?.id,
                    presentation: presentation,
                    message: host.message,
                    citations: host.citationSources,
                    isReservation: host.isSendPresentationReservation,
                    continuesUserBatch: host.continuesUserBatch,
                    hasFollowingUserBatch: host.hasFollowingUserBatch && host.index + 1 != dividerIndex,
                    isConversationTail: isConversationTail,
                    hasDivider: host.index == dividerIndex,
                    isCompression: host.index == dividerIndex && compressed,
                    layoutRequestID: activeCodeLayoutRequestID,
                    sendAnimationRequestID: sendAnimation?.id,
                    sendAnimationEnabled: rowSendAnimationEnabled,
                    isGroupConversation: isGroupConversation,
                    isDark: rowColorScheme == .dark
                )),
                content: AnyView(
                    conversationMessageHost(
                        host,
                        selection: selection,
                        isGroupConversation: isGroupConversation,
                        visibleTruncateIndex: piece?.isFirst == false ? -1 : dividerIndex,
                        bottomAnchorID: bottomAnchorID,
                        isConversationTail: isConversationTail,
                        userSendAnimationRequest: sendAnimation,
                        userSendAnimationEnabled: rowSendAnimationEnabled
                    )
                    .environment(\.markdownViewportSlice, piece)
                    .padding(.horizontal, 18)
                    .environment(rowModel)
                    .environment(\.colorScheme, rowColorScheme)
                    .environment(\.locale, rowLocale)
                    .environment(\.dynamicTypeSize, rowDynamicTypeSize)
                    .environment(\.layoutDirection, rowLayoutDirection)
                    .appFontEnvironment(rowFontPostScriptName)
                    .tint(rowActionColor)
                    .accentColor(rowActionColor)
                    .toggleStyle(SwitchToggleStyle(tint: rowSwitchColor))
                ),
                sendOrigin: host.index == dividerIndex ? nil
                    : sendAnimation?.origin
            )
        }
        if (visibleMessageCount > 0 && dividerIndex == visibleMessageCount)
            || isCompressing {
            rows.append(NativeChatRow(
                id: UUID(uuidString: "5EEB9CB8-1FDD-450A-8FB8-F96D5E355E0D")!,
                revision: AnyHashable(NativeChatAuxiliaryRevision(
                    showsDivider: dividerIndex == visibleMessageCount,
                    isCompression: dividerIndex == visibleMessageCount && compressed,
                    isCompressing: isCompressing,
                    presentation: presentation
                )),
                content: AnyView(
                    VStack(spacing: rowSpacing) {
                        if dividerIndex == visibleMessageCount { contextDivider }
                        if isCompressing {
                            HStack(spacing: 8) {
                                ProgressView().controlSize(.small)
                                Text(L10n.lookup("正在压缩上下文…"))
                                    .font(.system(size: 13))
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    .padding(.horizontal, 18)
                    .environment(rowModel)
                    .environment(\.colorScheme, rowColorScheme)
                    .environment(\.locale, rowLocale)
                    .environment(\.dynamicTypeSize, rowDynamicTypeSize)
                    .environment(\.layoutDirection, rowLayoutDirection)
                    .appFontEnvironment(rowFontPostScriptName)
                    .tint(rowActionColor)
                    .accentColor(rowActionColor)
                    .toggleStyle(SwitchToggleStyle(tint: rowSwitchColor))
                ),
                isMessage: false
            ))
        }
        let readingRowID = readingLayoutMessageID
        let transcript = NativeChatTranscript(
            rows: rows,
            configuration: NativeChatLayoutConfiguration(
                top: topContentSpacerHeight + messageListTopPadding,
                // Resolved in the viewport below; it must not make this
                // message-content construction observe input height changes.
                bottom: 0,
                gap: conversationMessageSpacing,
                readingTurnID: readingRowID,
                readingTopPadding: (usesSystemChatNavigation ? 0 : (usesLegacyTopSafeArea ? 58 : topContentSpacerHeight))
                    + NativeChatLayoutConfiguration.readingTopMargin,
                // Insets already reserve space around the content. Short
                // transcripts can rest at the same position at both edges.
                minimumIncludesTopInset: false,
                alignShortContentToBottom: false,
                bottomFollowClearance: 0
            ),
            publicationID: AnyHashable(publicationID),
            sessionID: AnyHashable(model.selectedConversationID),
            driver: nativeTranscriptDriver,
            hasEarlier: model.hasEarlierMessages,
            hasLater: hasLaterMessages,
            initialBottom: visibleMessageCount > 0 && !isFreshConversationFirstMessage && readingRowID == nil,
            holdsAutomaticBottomFollow: isUserMessageSendPositioning || readingRowID != nil,
            readingSendPlacementID: model.heldReadingTurn?.firstMessageID,
            readsRepliesFromStart: model.preferences.readsRepliesFromStart,
            allowsReadingEditFollow: model.preferences.autoScrollEnabled,
            readingGestureTurnID: model.readingTurn?.firstMessageID,
            committedReadingTurn: { [weak rowModel] in rowModel?.heldReadingTurn },
            onReadingTurnReachedEnd: resumeFollowingReadingTurn,
            streamingTailID: !hasLaterMessages && hosts.last?.message.isStreaming == true ? hosts.last?.message.id : nil,
            mutationLanding: nativeMutationLanding(for: publicationID),
            debugWindow: nativeTranscriptDebugWindow(
                start: model.messageWindowStartIndex,
                end: model.messageWindowEndIndex,
                total: model.totalMessageCountForSelectedConversation
            ),
            onGeometry: { geometry in
                guard geometry.publicationID == AnyHashable(publicationID),
                      bottomAnchorID == currentConversationBottomAnchorID,
                      publicationID.layoutRequestID == activeCodeLayoutRequestID else { return }
                nativeTranscriptGeometry.geometry = geometry
            },
            onCodeLayout: { frames in
                guard bottomAnchorID == currentConversationBottomAnchorID,
                      publicationID.layoutRequestID == activeCodeLayoutRequestID else { return }
                nativeTranscriptGeometry.codeFrames = frames
            },
            onAttach: { scrollView in
                nativeTranscriptRegistration.onStatusBarScrollToTop = {
                    requestMessageNavigation(.top)
                }
                if nativeTranscriptRegistration.attach(to: scrollView, box: chatScrollViewBox) {
                    advanceMessageReplacementIfReady(using: scrollProxy)
                    finishMessageReplacementIfReady()
                }
            },
            onDetach: { scrollView in
                if nativeTranscriptRegistration.scrollView === scrollView {
                    nativeTranscriptRegistration.release()
                }
            },
            onStatusBarScrollToTop: { scrollView in
                nativeTranscriptRegistration.requestStatusBarScrollToTop(from: scrollView)
            },
            onPageEarlier: {
                guard bottomAnchorID.positionRequest == currentConversationPositionRequest,
                      canLoadMessageWindow else { return false }
                return model.loadEarlierMessages()
            },
            onPageLater: {
                guard bottomAnchorID.positionRequest == currentConversationPositionRequest,
                      canLoadMessageWindow else { return false }
                return model.loadLaterMessages()
            }
        )
        // Build message hosts once for this content update. Safe-area changes
        // only copy the transcript value and update its viewport metrics.
        return GeometryReader { viewport in
            var input = transcript
            // The Duo cover can receive its final width after the fold animation, like a split pane.
            let reconcilesWidth = usesSystemChatNavigation || usesOuterDisplaySidebarButton
            input.configuration.reconcilesContainerWidth = reconcilesWidth
            input.configuration.bottom = composerBottomClearance
            if readingRowID != nil {
                // Use the normal one-line composer for the send landing guide.
                // Subsequent draft edits move the transcript through its editing owner.
                let editor = composerGeometry.inputHeight
                let extraLines = editor?.identity.conversationID == model.selectedConversationID
                    ? max(0, (editor?.height ?? 0) - composerLineHeight) : 0
                input.configuration.readingComposerHeight = max(0, composerHeight - extraLines)
            }
            input.configuration.bottomFollowClearance = max(0, composerOverlayBottomClearance - composerHeight)
            input.configuration.viewportInsets = UIEdgeInsets(
                top: usesLegacyTopSafeArea ? 0 : viewport.safeAreaInsets.top, left: 0,
                bottom: viewport.safeAreaInsets.bottom, right: 0
            )
            return input
                .frame(maxWidth: reconcilesWidth ? .infinity : nil, alignment: .leading)
                .background {
                    NativeTranscriptPreferences(relay: nativeTranscriptGeometry, publicationID: publicationID)
                }
                // The full viewport uses insets for container and keyboard
                // avoidance. Its outer surface still positions the composer.
                .ignoresSafeArea(.all, edges: usesLegacyTopSafeArea ? .bottom : .vertical)
        }
    }

    private var usesLegacyTopSafeArea: Bool {
        if #available(iOS 26.0, *) { return false }
        // Older phone layouts have no system scroll-edge effect. Keep the
        // collection itself below the status bar; its inset must not count
        // that same safe-area clearance a second time.
        return !usesSystemChatNavigation
    }

    private func nativeMutationLanding(
        for publication: NativeChatPublicationID
    ) -> NativeChatMutationLanding? {
        guard let request = messageReplacementRequest,
              request.codeDisclosure == nil,
              request.didCommit, !request.didRequestTargetReveal,
              request.usesNativeLanding || (!request.didIssueLanding && request.readingAnchorID == nil),
              let landingAnchorID = request.landingAnchorID,
              landingAnchorID == publication.anchorID,
              landingAnchorID == currentConversationBottomAnchorID,
              request.sourceAnchorID.positionRequest == landingAnchorID.positionRequest,
              messageReplacementLayoutSessionID == currentChatViewportSessionID,
              let targetID = request.targetMessageID,
              landingAnchorID.messageIDs.contains(targetID),
              let scrollView = chatScrollViewBox.scrollView,
              scrollView === nativeTranscriptDriver.scrollView,
              scrollView.window != nil,
              !model.isDrawerPresented,
              !hasConcreteNativeUserScrollOwnership,
              !messageReplacementLandingWasInterrupted(
                scrollView, expectedScrollViewIdentity: request.scrollViewIdentity
              ) else { return nil }
        let isReplacement = request.replacementMessage != nil || request.deletionReadingFraction != nil
            || (request.keepsExactBottom && !request.sourceAnchorID.messageIDs.contains(targetID))
        let target: NativeChatScrollTarget
        if request.keepsExactBottom {
            target = .bottom
        } else if let fraction = request.deletionReadingFraction {
            target = .row(targetID, UnitPoint(x: 0.5, y: fraction))
        } else if isReplacement {
            target = .rowBottom(targetID,
                min(request.readingAnchorMaxY ?? nativeViewportHeight - composerBottomClearance,
                    max(1, nativeViewportHeight - composerBottomClearance)))
        } else {
            target = .row(targetID, .top)
        }
        return NativeChatMutationLanding(
            requestID: request.id,
            sourcePublicationID: AnyHashable(NativeChatPublicationID(
                anchorID: request.sourceAnchorID, layoutRequestID: publication.layoutRequestID
            )),
            destinationPublicationID: AnyHashable(publication),
            scrollViewIdentity: request.scrollViewIdentity,
            removedID: request.message.id,
            targetID: targetID,
            isReplacement: isReplacement,
            target: target,
            onRejected: {
                if messageReplacementRequest?.id == request.id {
                    cancelMessageReplacementLanding()
                }
            },
            isCurrent: {
                messageReplacementRequest?.id == request.id
                    && messageReplacementRequest?.didCommit == true
                    && (request.usesNativeLanding || messageReplacementRequest?.didIssueLanding == false)
                    && messageReplacementLayoutSessionID == currentChatViewportSessionID
                    && model.selectedConversationID == request.message.conversationID
                    && !model.isDrawerPresented
            }
        )
    }

    private func nativeBottomPositionModifier(
        bottomAnchorID: ConversationBottomAnchorID,
        scrollProxy: ChatTranscriptProxy
    ) -> ChatNativeBottomPositionObserver {
        let modifier = ChatNativeBottomPositionModifier(
            nativeDriver: nativeTranscriptDriver,
            conversationID: model.selectedConversationID,
            request: model.conversationBottomReturnRequest,
            bottomAnchorID: bottomAnchorID,
            edgeRearmRequest: nativeBottomEdgeRearmRequest,
            sendExactBottomHandoffRequest: nativeSendExactBottomHandoffRequest,
            contentReadyAnchorID: nativeConversationContentReadyAnchorID,
            keyboardRequest: keyboardViewportPinRequest,
            keyboardBottomFollowIntent: keyboardBottomFollowIntent,
            keyboardDismissalRequest: keyboardDismissalViewportPinRequest,
            keyboardIsPresented: isComposerKeyboardPresented,
            pendingSendRequestID: model.pendingUserMessageSendPositionRequest.flatMap {
                $0.conversationID == model.selectedConversationID ? $0.id : nil
            },
            // The observer supplies current timing in its own dependency scope.
            keyboardMotionSource: composerKeyboardMotionSource,
            scrollViewBox: chatScrollViewBox,
            shouldPinToBottom: false,
            allowsAutomaticBottomFollow: allowsConversationAutoFollow,
            isOrdinaryConversationReturn: isOrdinaryConversationReturn,
            messageReplacementReleaseID: messageReplacementRequest?.didCommit == false
                ? messageReplacementRequest?.id : nil,
            onMessageReplacementPositionReleased: { anchorID, requestID in
                commitMessageReplacementAfterRelease(
                    requestID, sourceAnchorID: anchorID, using: scrollProxy
                )
            },
            shouldPauseStreamingFollowOnUserTouch: false,
            automaticReasoningCollapseOwnerID:
                automaticReasoningCollapseOwner?.id,
            automaticReasoningCollapseOwnerLifecycle:
                automaticReasoningCollapseOwnerLifecycle,
            automaticReasoningCollapseRearmRequest:
                automaticReasoningCollapseRearmRequest,
            messageTargetReleaseID:
                selectedMessageTargetNavigationRequest?.id,
            edgeNavigationReleaseID:
                currentEdgeNavigationNativeReleaseID,
            edgeNavigationSequence: currentEdgeNavigationSequence,
            onEdgeNavigationUserTouch: interruptEdgeNavigationForNativeTouch,
            sendPositionReleaseID:
                sendPositionNativeReleaseRequest,
            onBottomStateChanged: updateNativeBottomState,
            onAutomaticReasoningCollapseGeometry:
                reduceAutomaticReasoningCollapseGeometry,
            onAutomaticReasoningCollapseBottomRearmed:
                acknowledgeAutomaticReasoningCollapseBottomRearm,
            onScrollMotionChanged: updateNativeScrollMotionState,
            onScrollPhaseActivityChanged: { anchorID, isActive, isAtBottom, isNearBottom in
                updateNativeScrollPhaseActivityState(
                    anchorID: anchorID,
                    isActive: isActive,
                    isAtBottom: isAtBottom,
                    isNearBottom: isNearBottom
                )
                // keyboardDidHide can precede the existing viewport animator's
                // completion. Its real idle event hands the still-current send
                // back to the ordinary positioning path without a second timer.
                guard !isActive,
                      anchorID == currentConversationBottomAnchorID,
                      !nativeTranscriptDriver.externalViewportMotion,
                      activeUserMessageSendPositionRequestID == nil,
                      let request = model.pendingUserMessageSendPositionRequest,
                      request.conversationID == model.selectedConversationID else { return }
                ChatBottomTrace.log(
                    "SEND_LIFECYCLE_RESUME reason=nativeViewportIdle"
                        + " request=\(ChatBottomTrace.shortID(request.id)) "
                        + chatBottomTraceState
                )
                scheduleUserMessageSendPositioning(request, using: scrollProxy)
            },
            onSystemScrollToTopStarted: beginSystemScrollToTop,
            onMessageTargetPositionReleased:
                acknowledgeMessageTargetPositionRelease,
            onEdgeNavigationPositionReleased: { anchorID, releaseID in
                acknowledgeEdgeNavigationPositionRelease(
                    anchorID,
                    releaseID,
                    using: scrollProxy
                )
            },
            onSendPositionReleased: { anchorID, releaseID in
                acknowledgeSendPositionRelease(
                    anchorID,
                    releaseID,
                    using: scrollProxy
                )
            }
        )
        return ChatNativeBottomPositionObserver(
            scrollInteraction: scrollInteraction,
            shouldPinToBottomAccess: { shouldKeepNativeBottomPosition },
            shouldPauseStreamingFollowOnUserTouchAccess:
                { shouldPauseStreamingFollowOnNativeTouch },
            modifier: modifier
        )
    }

    private func ordinaryConversationTranscript(
        visibleMessages: [ChatMessage],
        renderedMessageHosts: [ConversationMessageHost],
        isGroupConversation: Bool,
        bottomAnchorID: ConversationBottomAnchorID,
        sendPresentationNativeReleaseID: UUID?,
        automaticReasoningCollapseObservation: AutomaticReasoningCollapseObservation?
    ) -> some View {
        let scrollProxy = ChatTranscriptProxy(native: nativeTranscriptDriver)
        let surface = VStack(spacing: 0) {
            nativeTranscript(
                renderedMessageHosts,
                isGroupConversation: isGroupConversation,
                visibleMessageCount: visibleMessages.count,
                bottomAnchorID: bottomAnchorID,
                scrollProxy: scrollProxy
            )
            .coordinateSpace(name: "chat-scroll")
            // This measures the outer transcript surface. Its safe area comes
            // from the persistent header surrounding the empty/message branch.
            // Keep its size for page minimum height and keyboard expansion;
            // native message visibility uses the mounted collection instead.
            .onGeometryChange(for: CGFloat.self) { proxy in
                proxy.size.height
            } action: { height in
                let previousHeight = chatSurfaceHeight
                chatSurfaceHeight = height
                guard height > 0, abs(previousHeight - height) > 0.5 else { return }
                let isKeyboardDismissalViewportExpansion = previousHeight > 100
                    && height > previousHeight + 80
                    && model.isComposerFocused
                    && autoFollowEngaged
                    && !isUserScrollActive
                if isKeyboardDismissalViewportExpansion {
                    isKeyboardDismissalGeometryRecoveryActive = true
                    ChatBottomTrace.log(
                        "KEYBOARD_DISMISS_GEOMETRY_OWNERSHIP"
                            + " oldHeight=\(String(format: "%.1f", previousHeight))"
                            + " newHeight=\(String(format: "%.1f", height)) "
                            + chatBottomTraceState
                    )
                }
                ChatBottomTrace.log(
                    "VIEWPORT_HEIGHT old=\(String(format: "%.1f", previousHeight))"
                        + " new=\(String(format: "%.1f", height)) "
                        + chatBottomTraceState
                )
                #if DEBUG
                navigationStressLog("viewport height \(height)")
                #endif
            }
            .onGeometryChange(for: CGRect.self) { proxy in
                proxy.frame(in: .global)
            } action: { frame in
                guard frame != .zero else { return }
                let previousFrame = scrollViewportFrame
                guard previousFrame == .zero
                    || abs(previousFrame.maxY - frame.maxY) > 0.5
                    || abs(previousFrame.minY - frame.minY) > 0.5
                    || abs(previousFrame.height - frame.height) > 0.5 else { return }
                scrollViewportFrame = frame
                ChatBottomTrace.log(
                    "VIEWPORT_FRAME"
                        + " oldMinY=\(String(format: "%.1f", previousFrame.minY))"
                        + " oldMaxY=\(String(format: "%.1f", previousFrame.maxY))"
                        + " newMinY=\(String(format: "%.1f", frame.minY))"
                        + " newMaxY=\(String(format: "%.1f", frame.maxY)) "
                        + chatBottomTraceState
                )
            }
            .modifier(
                nativeBottomPositionModifier(
                    bottomAnchorID: bottomAnchorID,
                    scrollProxy: scrollProxy
                )
            )
            .id(model.selectedConversationID)
            .scrollDismissesKeyboard(.interactively)
            .simultaneousGesture(
                TapGesture().onEnded {
                    // SwiftUI can end this simultaneous tap before the
                    // collection finishes its real pan. That touch belongs
                    // to scrolling and must not also dismiss the keyboard.
                    if let scrollView = chatScrollViewBox.scrollView,
                       scrollView === nativeTranscriptDriver.scrollView,
                       scrollView.isDragging {
                        #if DEBUG
                        ChatBottomTrace.log("TRANSCRIPT_TAP_IGNORED reason=nativeDrag " + chatBottomTraceState)
                        #endif
                        return
                    }
                    #if DEBUG
                    ChatBottomTrace.log("TRANSCRIPT_TAP_RECOGNIZED " + chatBottomTraceState)
                    #endif
                    clearAutomaticReasoningCollapseAuthorization(
                        reason: "transcriptTap"
                    )
                    cancelMessageTargetNavigationForUserInteraction()
                    cancelMessageNavigationForUserInteraction(reason: "transcriptTap")
                    // A transcript tap makes the visible geometry the
                    // new reading position for the next adjacent jump.
                    navigationAnchorMessageID = nil
                    // A selected message can be the first responder too.
                    // Dismiss only our input so UIKit keeps owning its
                    // selection highlight, handles, and edit-menu toggles.
                    ComposerTextSelectionInteractionGate.focusedComposerInput?
                        .resignFirstResponder()
                }
            )
            .observeTranscriptDrag(
                DragGesture(minimumDistance: 4)
                    .onChanged { value in
                        if scrollDragIsVertical == nil {
                            guard max(abs(value.translation.width), abs(value.translation.height)) >= 8 else { return }
                            scrollDragIsVertical = isVerticalScrollDrag(value)
                        }
                        guard scrollDragIsVertical == true else { return }
                        // The outer gesture can finish over an animated viewport
                        // without the transcript ever receiving a native pan.
                        // Only the actual scroll view may take keyboard motion.
                        // Its phase callback also claims late/diagonal pans.
                        guard isNativeVerticalScrollMotionArmed
                            || chatScrollViewBox.scrollView.map({
                                $0 === nativeTranscriptDriver.scrollView && $0.isDragging
                            }) == true else { return }
                        if !isVerticalScrollGestureActive,
                           !isNativeVerticalScrollMotionArmed {
                            prepareForChatUserScroll()
                        }
                        isVerticalScrollGestureActive = true
                        armChatUserScrollMotion()
                    }
                    .onEnded { value in
                        let didEndVerticalDrag = scrollDragIsVertical == true
                            || isVerticalScrollDrag(value)
                        if didEndVerticalDrag {
                            ChatBottomTrace.log(
                                "DRAG_END vertical=true dx=\(String(format: "%.1f", value.translation.width))"
                                    + " dy=\(String(format: "%.1f", value.translation.height)) "
                                    + chatBottomTraceState
                            )
                        }
                        // Release SwiftUI's drag ownership before
                        // promoting a button tap queued during tracking.
                        scrollDragIsVertical = nil
                        isVerticalScrollGestureActive = false
                        schedulePendingMessageNavigationPromotion()
                        guard didEndVerticalDrag else { return }
                        updateNavigationVisibility(isScrolling: false)
                    }
            )
        }

        let measuredSurface = surface
        .onPreferenceChange(CodeDisclosureLayoutPreferenceKey.self) { frames in
            acknowledgeCodeDisclosureLayout(frames, using: scrollProxy)
        }
        .onPreferenceChange(MessageFramePreferenceKey.self) { snapshot in
            StreamLayoutWorkProbe.hit("root.messageFramePreference")
            guard let snapshot,
                  snapshot.anchorID == bottomAnchorID else { return }
            if let requestID = activeCodeLayoutRequestID,
               snapshot.layoutRequestID != requestID { return }
            let tailMessageID = snapshot.anchorID.messageIDs.last
            let previousTailFrame = messageFramesAnchorID == snapshot.anchorID
                ? tailMessageID.flatMap { messageFrames[$0] }
                : nil
            let observedTailFrame = tailMessageID.flatMap {
                snapshot.frames[$0]
            }
            if messageFramesAnchorID != snapshot.anchorID
                || previousTailFrame != observedTailFrame {
                messageFrameGeneration &+= 1
            }
            if let observation = automaticReasoningCollapseObservation,
               observation.anchorID == snapshot.anchorID,
               observation.tailMessageID == tailMessageID,
               observation.finishedAt == nil,
               observation.isStreaming,
               observation.autoCollapseEnabled,
               observation.isExpanded,
               !observation.hasVisibleText,
               manualStreamingReasoningCollapseSuppression
                != ManualStreamingReasoningCollapseKey(
                    anchorID: observation.anchorID,
                    tailMessageID: observation.tailMessageID,
                    segmentID: observation.segmentID
                ),
               let observedTailFrame,
               observedTailFrame.minX.isFinite,
               observedTailFrame.minY.isFinite,
               observedTailFrame.width.isFinite,
               observedTailFrame.height.isFinite,
               nativeViewportHeight > 0,
               observedTailFrame.maxY > 0,
               observedTailFrame.minY < nativeViewportHeight,
               let scrollView = chatScrollViewBox.scrollView,
               scrollView.window != nil,
               scrollView.bounds.height > 0,
               scrollView.contentSize.height.isFinite,
               scrollView.contentOffset.y.isFinite,
               scrollView.adjustedContentInset.top.isFinite,
               // Programmatic bottom following may still be in its
               // native animation phase when the final expanded
               // reasoning frame becomes concrete. Reject only
               // real user motion here; otherwise the collapse can
               // lose its last usable pre-shrink checkpoint.
               !isVerticalScrollGestureActive,
               !isNativeVerticalScrollMotionArmed,
               !nativeScrollHasActiveTouch(scrollView),
               !scrollView.isTracking,
               !scrollView.isDragging,
               !scrollView.isDecelerating,
               currentUIKitBottomState?.isAtBottom == true {
                let minimumOffsetY =
                    -scrollView.adjustedContentInset.top
                automaticReasoningExpandedCheckpoint =
                    AutomaticReasoningExpandedCheckpoint(
                        anchorID: observation.anchorID,
                        tailMessageID: observation.tailMessageID,
                        segmentID: observation.segmentID,
                        frameGeneration: messageFrameGeneration,
                        frame: observedTailFrame,
                        scrollViewIdentity:
                            ObjectIdentifier(scrollView),
                        contentHeight:
                            scrollView.contentSize.height,
                        contentOffsetY:
                            scrollView.contentOffset.y,
                        minimumOffsetY: minimumOffsetY,
                        adjustedContentInsetBottom:
                            scrollView.adjustedContentInset.bottom
                    )
                ChatBottomTrace.log(
                    "REASONING_COLLAPSE_CHECKPOINT"
                        + " generation=\(messageFrameGeneration)"
                        + " tail=\(ChatBottomTrace.shortID(observation.tailMessageID))"
                        + " segment=\(ChatBottomTrace.shortID(observation.segmentID))"
                        + " minY=\(String(format: "%.1f", observedTailFrame.minY))"
                        + " maxY=\(String(format: "%.1f", observedTailFrame.maxY))"
                        + " height=\(String(format: "%.1f", observedTailFrame.height)) "
                        + " contentH=\(String(format: "%.1f", scrollView.contentSize.height))"
                        + " offsetY=\(String(format: "%.1f", scrollView.contentOffset.y)) "
                        + chatBottomTraceState
                )
            }
            messageFramesAnchorID = snapshot.anchorID
            messageFramesLayoutRequestID = snapshot.layoutRequestID
            messageFrames = snapshot.frames
            advanceMessageReplacementIfReady(using: scrollProxy)
            finishMessageReplacementIfReady()
            updateOffscreenStreamingDisplayLease()
            if let request = model.pendingUserMessageSendPositionRequest,
               keyboardUnifiedSendHandoff?.requestID == request.id {
                _ = finishKeyboardUnifiedSendHandoffIfReady(request)
            }
            if let tailMessageID = bottomAnchorID.messageIDs.last,
               let tailFrame = snapshot.frames[tailMessageID] {
                VersionFlashTrace.recordOnce(
                    "tailFrame-\(bottomAnchorID.positionRequest.request)-\(tailMessageID)",
                    "TAIL_FRAME"
                        + " conv=\(VersionFlashTrace.identifierToken(bottomAnchorID.positionRequest.conversationID))"
                        + " req=\(bottomAnchorID.positionRequest.request)"
                        + " msg=\(VersionFlashTrace.identifierToken(tailMessageID))"
                        + " minY=\(String(format: "%.1f", Double(tailFrame.minY)))"
                        + " maxY=\(String(format: "%.1f", Double(tailFrame.maxY)))"
                        + " height=\(String(format: "%.1f", Double(tailFrame.height)))"
                )
            }
            let hadAutomaticCollapseOwner =
                automaticReasoningCollapseOwner?.id.anchorID
                    == snapshot.anchorID
            advanceAutomaticReasoningCollapseOwnerIfPossible(
                anchorID: snapshot.anchorID
            )
            if hadAutomaticCollapseOwner
                || automaticReasoningCollapseOwner?.id.anchorID
                    == snapshot.anchorID {
                return
            }
            guard let bottomSnapshot = latestConversationBottomAnchorFrame,
                  bottomSnapshot.anchorID == bottomAnchorID,
                  let tailMessageID = bottomSnapshot.anchorID.messageIDs.last,
                  messageFrames[tailMessageID] != nil else { return }
            handleConversationBottomAnchorFrame(bottomSnapshot, using: scrollProxy, source: "message")
        }
        .onPreferenceChange(ConversationBottomAnchorFramePreferenceKey.self) { snapshot in
            StreamLayoutWorkProbe.hit("root.bottomFramePreference")
            handleConversationBottomAnchorFrame(snapshot, using: scrollProxy, source: "bottom")
            advanceMessageReplacementIfReady(using: scrollProxy)
            finishMessageReplacementIfReady()
        }

        let appearedSurface = measuredSurface
        .onAppear {
            completeFreshConversationBottomHandoffIfNeeded()
            if model.pendingMessageTargetNavigationRequest?.conversationID
                == model.selectedConversationID {
                schedulePendingMessageTargetNavigation()
            } else if let request = model.pendingUserMessageSendPositionRequest {
                scheduleUserMessageSendPositioning(request, using: scrollProxy)
            } else {
                scheduleConversationReturn(using: scrollProxy)
            }
        }
        .onDisappear {
            releaseOffscreenStreamingDisplayLease(
                reason: "chatDisappear"
            )
        }
        .onChange(of: bottomAnchorID) { previousAnchorID, currentAnchorID in
            // Native replacement layout is fenced by the conversation return
            // session and the request's landing anchor, not an eager row limit.
            if messageReplacementLayoutSessionID != currentChatViewportSessionID {
                messageReplacementLayoutSessionID = nil
            }
            if let deletion = messageReplacementRequest,
               (deletion.landingAnchorID ?? deletion.sourceAnchorID)
                != currentAnchorID {
                cancelMessageReplacementLanding()
            }
            codeDisclosureStore.retain(messageIDs: Set(currentAnchorID.messageIDs))
            if previousAnchorID != currentAnchorID {
                releaseOffscreenStreamingDisplayLease(
                    reason: "conversationPositionChanged"
                )
                cancelAutomaticReasoningCollapseOwner(
                    reason: "anchorChanged"
                )
            }
            if VersionFlashTrace.isEnabled {
                let previousTail = previousAnchorID.messageIDs.last
                    .map(VersionFlashTrace.identifierToken)
                    ?? "nil"
                let currentTail = currentAnchorID.messageIDs.last
                    .map(VersionFlashTrace.identifierToken)
                    ?? "nil"
                let hostTailMessage = visibleMessages.last
                let hostTailMatchesAnchor = hostTailMessage?.id
                    == currentAnchorID.messageIDs.last
                let currentTailMessage = hostTailMatchesAnchor
                    ? hostTailMessage
                    : nil
                VersionFlashTrace.record(
                    "ANCHOR_COMMIT"
                        + " oldConv=\(VersionFlashTrace.identifierToken(previousAnchorID.positionRequest.conversationID))"
                        + " oldReq=\(previousAnchorID.positionRequest.request)"
                        + " oldRows=\(previousAnchorID.messageIDs.count)"
                        + " oldTail=\(previousTail)"
                        + " conv=\(VersionFlashTrace.identifierToken(currentAnchorID.positionRequest.conversationID))"
                        + " req=\(currentAnchorID.positionRequest.request)"
                        + " rows=\(currentAnchorID.messageIDs.count)"
                        + " tail=\(currentTail)"
                        + " hostTail=\(hostTailMessage.map { VersionFlashTrace.identifierToken($0.id) } ?? "nil")"
                        + " hostTailMatches=\(hostTailMatchesAnchor)"
                        + " tailVersion=\(currentTailMessage.map { String($0.version) } ?? "nil")"
                        + " tailGroup=\(currentTailMessage.map { VersionFlashTrace.opaqueToken($0.versionGroupKey) } ?? "nil")"
                )
            }
            if latestConversationBottomAnchorFrame?.anchorID != currentAnchorID {
                latestConversationBottomAnchorFrame = nil
            }
            if nativeConversationContentReadyAnchorID != currentAnchorID {
                nativeConversationContentReadyAnchorID = nil
            }
            if messageFramesAnchorID != currentAnchorID {
                messageFramesAnchorID = nil
                messageFrames = [:]
            }
            if pendingKeyboardViewportPin?.anchorID != currentAnchorID {
                pendingKeyboardViewportPin = nil
                cancelKeyboardNativeSettleWatcher()
            }
            if activeUserMessageSendPositionRequestID == nil,
               let request = model.pendingUserMessageSendPositionRequest,
               request.conversationID == model.selectedConversationID {
                let releaseBecameStale =
                    sendPositionNativeReleaseRequest?.requestID == request.id
                    && sendPositionNativeReleaseRequest?.sourceAnchorID
                        != currentAnchorID
                let acknowledgementBecameStale =
                    acknowledgedSendPositionNativeRelease?.requestID == request.id
                    && acknowledgedSendPositionNativeRelease?.sourceAnchorID
                        != currentAnchorID
                if releaseBecameStale || acknowledgementBecameStale {
                    // A fast provider completion can replace the
                    // visible tail during the two-turn native edge
                    // release. Rekey the exact same send request to
                    // the new revision instead of waiting forever
                    // for an acknowledgement that must be dropped.
                    clearSendPositionNativeRelease(for: request.id)
                    scheduleUserMessageSendPositioning(
                        request,
                        using: scrollProxy
                    )
                }
            }
        }

        let navigableSurface = appearedSurface
        .onChange(of: navigationRequest) { _, request in
            guard let request,
                  request.positionRequest == currentConversationPositionRequest else { return }
            switch request.action {
            case .top:
                // The iOS 18 modifier first releases any retained
                // semantic bottom edge. Its typed acknowledgement
                // starts the window mutation and proxy animation.
                break
            case .previousUserMessage:
                scrollToAdjacentUserMessage(direction: -1, using: scrollProxy, request: request)
            case .nextUserMessage:
                scrollToAdjacentUserMessage(direction: 1, using: scrollProxy, request: request)
            case let .message(messageID):
                scrollToMessage(messageID, using: scrollProxy, request: request)
            case .bottom:
                break
            }
        }
        .onChange(
            of: ConversationPositionRequestKey(
                conversationID: model.selectedConversationID,
                request: model.conversationBottomReturnRequest
            )
        ) { previous, current in
            ChatBottomTrace.log(
                "CONVERSATION_CHANGE old=\(ChatBottomTrace.shortID(previous.conversationID))/\(previous.request)"
                    + " new=\(ChatBottomTrace.shortID(current.conversationID))/\(current.request) "
                    + chatBottomTraceState
            )
            #if DEBUG
            navigationStressLog(
                "position change \(previous.conversationID.uuidString.prefix(5))/\(previous.request) -> "
                    + "\(model.selectedConversation?.title ?? "?") "
                    + "\(current.conversationID.uuidString.prefix(5))/\(current.request) "
                    + "messages=\(model.messages.count) window=\(model.messageWindowStartIndex)..<\(model.messageWindowEndIndex)"
            )
            #endif
            if previous != current {
                cancelMessageReplacementLanding()
                concreteFavoriteTargetMessageID = nil
                cancelAutomaticReasoningCollapseOwner(
                    reason: "conversationPositionChanged"
                )
                invalidateVersionReplacement(reason: "conversationChange")
                landedMessageTargetRequest = nil
                pendingKeyboardViewportPin = nil
                cancelKeyboardNativeSettleWatcher()
                isNativeScrollPhaseActive = false
                streamingFollowTouchPauseAnchorID = nil
                let hadActiveNavigation = navigationRequest != nil
                    || navigationScrollTask != nil
                    || pendingNavigationRequest != nil
                navigationScrollTask?.cancel()
                navigationScrollTask = nil
                navigationRequest = nil
                cancelPendingMessageNavigation()
                if hadActiveNavigation {
                    isNativeVerticalScrollMotionArmed = false
                    interruptNativeScrollMotion()
                }
            }
            if previous.conversationID != current.conversationID {
                // A picker belongs to the conversation where it opened.
                // Clearing its identity also invalidates an in-flight
                // dismissal completion before it can open an old sheet.
                if reactionPicker != nil { reactionPicker = nil }
                if reactionMoreMenu != nil { reactionMoreMenu = nil }
                messageViewportTransitionCoordinator.cancelAll(
                    reason: "conversationChanged"
                )
                activatedCoveredMessageTargetRequestID = nil
                keyboardViewportPinTask?.cancel()
                keyboardViewportPinTask = nil
                invalidateKeyboardDismissalTransition()
                keyboardBottomFollowIntent = false
                isNativeVerticalScrollMotionArmed = false
                isNativeScrollPhaseActive = false
                if newConversationFirstMessageID != current.conversationID {
                    newConversationFirstMessageID = nil
                }
                if newConversationFollowSuppressionID != current.conversationID {
                    newConversationFollowSuppressionID = nil
                }
                navigationAnchorMessageID = nil
                // The destination can publish its row frames before
                // this selection callback. Discard only an obsolete
                // revision, as the bottom-anchor callback does.
                if messageFramesAnchorID != currentConversationBottomAnchorID {
                    messageFramesAnchorID = nil
                    messageFrames = [:]
                }
                lastKnownNearBottom = true
                lastMeasuredNearBottom = false
                lastMeasuredAtBottom = false
                isQuickReturnToBottomVisible = false
            }
            // A selection updates both fields in one transaction.
            // Observe their composite value so the stable chat host
            // submits exactly one return-to-bottom operation.
            if model.pendingMessageTargetNavigationRequest?.conversationID
                == current.conversationID {
                schedulePendingMessageTargetNavigation()
            } else if let request = model.pendingUserMessageSendPositionRequest,
               request.conversationID == current.conversationID {
                scheduleUserMessageSendPositioning(request, using: scrollProxy)
            } else {
                scheduleConversationReturn(using: scrollProxy)
            }
        }
        .onChange(of: model.pendingUserMessageSendPositionRequest) { _, request in
            guard let request else {
                keyboardUnifiedSendHandoff = nil
                cancelUserMessageSendPositioning(consumingPendingRequest: false)
                return
            }
            if keyboardUnifiedSendHandoff?.requestID != request.id {
                keyboardUnifiedSendHandoff = nil
            }
            cancelCodeDisclosure(reason: "sendRequested")
            cancelAutomaticReasoningCollapseOwner(
                reason: "sendRequested"
            )
            scheduleUserMessageSendPositioning(request, using: scrollProxy)
        }
        .onChange(of: sendPresentationNativeReleaseID) { _, requestID in
            guard let requestID else { return }
            beginKeyboardUnifiedSendHandoff(requestID: requestID)
        }
        .onChange(of: isComposerKeyboardPresented) { wasPresented, isPresented in
            guard wasPresented,
                  !isPresented,
                  let request = model.pendingUserMessageSendPositionRequest,
                  request.conversationID == model.selectedConversationID else {
                return
            }
            ChatBottomTrace.log(
                "SEND_LIFECYCLE_RESUME reason=keyboardDidHide"
                    + " request=\(ChatBottomTrace.shortID(request.id)) "
                    + chatBottomTraceState
            )
            scheduleUserMessageSendPositioning(request, using: scrollProxy)
        }
        .onChange(of: model.pendingMessageTargetNavigationRequest) { _, request in
            if activatedCoveredMessageTargetRequestID != nil,
               activatedCoveredMessageTargetRequestID != request?.id {
                activatedCoveredMessageTargetRequestID = nil
            }
            if let concreteFavoriteTargetMessageID,
               concreteFavoriteTargetMessageID != request?.messageID {
                self.concreteFavoriteTargetMessageID = nil
            }
            if request != nil {
                cancelCodeDisclosure(reason: "messageTargetRequested")
                cancelAutomaticReasoningCollapseOwner(
                    reason: "messageTargetRequested"
                )
            }
            guard request?.conversationID == model.selectedConversationID else {
                messageTargetNavigationTask?.cancel()
                messageTargetNavigationTask = nil
                messageTargetCoordinatorRequestID = nil
                nativeReleasedMessageTargetRequestID = nil
                return
            }
            schedulePendingMessageTargetNavigation()
        }
        .onChange(of: model.isFavoritesPresented) { _, isPresented in
            if !isPresented,
               model.pendingMessageTargetNavigationRequest?.conversationID
                == model.selectedConversationID {
                schedulePendingMessageTargetNavigation()
            }
        }

        let followingSurface = navigableSurface
        .onChange(of: model.preferences.autoScrollEnabled) { _, enabled in
            if !enabled {
                cancelAutomaticReasoningCollapseOwner(
                    reason: "autoScrollDisabled"
                )
                invalidateVersionReplacement(reason: "autoScrollDisabled")
                cancelUserMessageSendPositioning(consumingPendingRequest: true)
                keyboardViewportPinTask?.cancel()
                keyboardViewportPinTask = nil
                pendingKeyboardViewportPin = nil
                invalidateKeyboardDismissalTransition()
                keyboardBottomFollowIntent = false
                streamingTailRecoveryTask?.cancel()
                streamingTailRecoveryTask = nil
                autoFollowEngaged = false
                nativeTranscriptDriver.releasePosition(userOwned: true)
            } else {
                autoFollowEngaged = !isMessageTargetNavigationOwned
                    && lastKnownNearBottom
            }
        }
        .onChange(of: keyboardViewportPinRequest) { _, _ in
            cancelMessageReplacementLanding()
            scheduleKeyboardViewportPin()
        }
        .onChange(of: visibleMessages.last?.id) { _, _ in
            completeFreshConversationBottomHandoffIfNeeded()
            finishRegenerationTargetNavigationIfNeeded()
        }
        .onChange(of: automaticReasoningCollapseObservation) {
            previousObservation,
            observation in
            updateAutomaticReasoningCollapseAuthorization(
                from: previousObservation,
                to: observation
            )
        }
        .onChange(of: visibleMessages.last?.updatedAt) { _, _ in
            completeFreshConversationBottomHandoffIfNeeded()
            if abandonAutomaticReasoningCollapseOwnerForChangedTailIdentityIfNeeded() {
                return
            }
            if model.selectedConversationIsStreaming,
               shouldKeepNativeBottomPosition,
               nativeConversationContentReadyAnchorID
                == currentConversationBottomAnchorID {
                // The current native bottom owner has acknowledged
                // this exact row revision, so its geometry correction
                // exclusively owns ordinary stream growth. A
                // proxy task here would submit a second bottom command
                // for the same display update.
                streamingTailRecoveryTask?.cancel()
                streamingTailRecoveryTask = nil
                ChatBottomTrace.log(
                    "STREAM_FOLLOW_SKIP reason=nativeReady "
                        + chatBottomTraceState
                )
            } else {
                // Re-arm only authorised completed-content changes;
                // active stream growth keeps the existing layout owner.
                scheduleStreamingFollow()
            }
        }

        let drawerObservedSurface = followingSurface
        .background {
            ChatDrawerPresentationObserver { isPresented in
                if isPresented {
                    // Use the existing semantic event, before the idle
                    // cleanup gate; there is no drawer-frame observer.
                    if reactionPicker != nil { reactionPicker = nil }
                    if reactionMoreMenu != nil { reactionMoreMenu = nil }
                    guard hasActiveDrawerOpeningCleanupWork else {
                        return
                    }
                    cancelCodeDisclosure(reason: "drawerPresented")
                    cancelAutomaticReasoningCollapseOwner(
                        reason: "drawerPresented"
                    )
                    cancelMessageTargetNavigationForUserInteraction()
                    invalidateVersionReplacement(reason: "drawerPresented")
                    cancelMessageReplacementLanding()
                    cancelUserMessageSendPositioning(consumingPendingRequest: true)
                    pendingKeyboardViewportPin = nil
                    cancelMessageNavigationForUserInteraction(reason: "drawerPresented")
                    navigationAnchorMessageID = nil
                    isNativeVerticalScrollMotionArmed = false
                    isNativeScrollPhaseActive = false
                    // Do not keep relaying out a long TextKit message while
                    // the horizontal drawer transition owns the frame.
                    conversationReturnTask?.cancel()
                    conversationReturnTask = nil
                    keyboardViewportPinTask?.cancel()
                    keyboardViewportPinTask = nil
                    if hasActiveKeyboardDismissalWork {
                        invalidateKeyboardDismissalTransition()
                    }
                    keyboardBottomFollowIntent = false
                } else if model.pendingMessageTargetNavigationRequest?.conversationID
                    == model.selectedConversationID {
                    schedulePendingMessageTargetNavigation()
                } else if let latestConversationBottomAnchorFrame {
                    // Selection happens while chat scrolling is disabled
                    // behind the drawer. Apply the pending native edge only
                    // after the drawer releases scroll ownership.
                    handleConversationBottomAnchorFrame(
                        latestConversationBottomAnchorFrame,
                        using: scrollProxy
                    )
                }
            }
        }
        return drawerObservedSurface
    }

    var body: some View {
        @Bindable var model = model
        let visibleMessages = messagesForCodeDisclosureLayout(model.messages)
        // MessageRow reads group-specific layout and appearance several times.
        // Resolve the selected conversation once instead of rescanning per row.
        let isGroupConversation = model.selectedConversationIsGroupChat
        let bottomAnchorID = ConversationBottomAnchorID(
            positionRequest: ConversationPositionRequestKey(
                conversationID: model.selectedConversationID,
                request: model.conversationBottomReturnRequest
            ),
            messageIDs: visibleMessages.map(\.id)
        )
        let sendPresentationNativeReleaseID: UUID? = {
            guard isComposerKeyboardPresented,
                  activeUserMessageSendPositionRequestID == nil,
                  let gate = model.sendPresentationGate,
                  let request = model.pendingUserMessageSendPositionRequest,
                  gate.requestID == request.id,
                  gate.conversationID == model.selectedConversationID,
                  gate.userMessageID == request.messageID,
                  bottomAnchorID.messageIDs.last == request.messageID,
                  messageFramesAnchorID == bottomAnchorID,
                  let frame = messageFrames[request.messageID],
                  frame.width > 0,
                  frame.height > 0,
                  frame.maxY > 0,
                  frame.minY < nativeViewportHeight,
                  let scrollView = chatScrollViewBox.scrollView,
                  scrollView.window != nil,
                  !nativeScrollHasActiveTouch(scrollView),
                  !scrollView.isTracking,
                  !scrollView.isDragging,
                  !scrollView.isDecelerating,
                  !isNativeScrollAnimating(scrollView) else { return nil }
            return request.id
        }()
        let citationSourcesByMessageID = citationPreparationCache.sourcesByMessageID(
            conversationID: model.selectedConversationID,
            from: visibleMessages,
            retentionTurns: model.preferences.searchToolResultRetentionTurns
        )
        let messageHosts = visibleMessages.enumerated().map { index, message in
            ConversationMessageHost(
                id: .message(message.id),
                index: index,
                message: message,
                citationSources: citationSourcesByMessageID[message.id] ?? [],
                isSendPresentationReservation: false,
                continuesUserBatch: message.continuesUserBatch(after: index > 0 ? visibleMessages[index - 1] : nil),
                hasFollowingUserBatch: index + 1 < visibleMessages.count
                    && visibleMessages[index + 1].continuesUserBatch(after: message)
            )
        }
        let renderedMessageHosts: [ConversationMessageHost] = {
            guard let gate = model.sendPresentationGate,
                  let reservation = model.sendPresentationAssistantReservation,
                  visibleMessages.last?.id == gate.userMessageID,
                  !visibleMessages.contains(where: {
                      $0.id == reservation.id
                  }) else { return messageHosts }
            return messageHosts + [
                ConversationMessageHost(
                    id: .message(reservation.id),
                    index: visibleMessages.count,
                    message: reservation,
                    citationSources: [],
                    isSendPresentationReservation: true,
                    continuesUserBatch: false,
                    hasFollowingUserBatch: false
                )
            ]
        }()
        let automaticReasoningCollapseObservation:
            AutomaticReasoningCollapseObservation? = {
                guard let tailMessage = visibleMessages.last,
                      tailMessage.role == .assistant,
                      let lastSegment = tailMessage.reasoningSegments.last else {
                    return nil
                }
                let autoCollapseEnabled = model.preferences.autoCollapseThinking
                let isThinking = lastSegment.finishedAt == nil
                    && tailMessage.isStreaming
                let isExpanded = !model.preferences.fullyCollapseThinking
                    && (isThinking
                        || (!autoCollapseEnabled && lastSegment.finishedAt != nil)
                        || lastSegment.expanded)
                return AutomaticReasoningCollapseObservation(
                    anchorID: bottomAnchorID,
                    tailMessageID: tailMessage.id,
                    segmentID: lastSegment.id,
                    finishedAt: lastSegment.finishedAt,
                    messageUpdatedAt: tailMessage.updatedAt,
                    isStreaming: tailMessage.isStreaming,
                    autoCollapseEnabled: autoCollapseEnabled,
                    isExpanded: isExpanded,
                    hasVisibleText: !tailMessage.text.isEmpty
                )
            }()

        ZStack {
            ChatBackgroundView(profile: model.selectedConversationDisplayAssistant)

            // Keep the native scroll view and its system edge registration
            // mounted before the first send, including while typing in an
            // empty chat. The empty overlay owns input and accessibility.
            ordinaryConversationTranscript(
                visibleMessages: visibleMessages,
                renderedMessageHosts: renderedMessageHosts,
                isGroupConversation: isGroupConversation,
                bottomAnchorID: bottomAnchorID,
                sendPresentationNativeReleaseID: sendPresentationNativeReleaseID,
                automaticReasoningCollapseObservation: automaticReasoningCollapseObservation
            )
            .modifier(
                ConversationSwitchFadeModifier(
                    conversationID: model.selectedConversationID
                )
            )
            .allowsHitTesting(!visibleMessages.isEmpty)
            .accessibilityHidden(visibleMessages.isEmpty)

            if visibleMessages.isEmpty {
                emptyConversationArtwork
                    .modifier(ComposerOverlayPadding(geometry: composerGeometry))
                    .ignoresSafeArea(.container, edges: usesSystemChatNavigation ? [] : .top)
                    .contentShape(Rectangle())
                    .onAppear {
                        if reactionPicker != nil { reactionPicker = nil }
                        if reactionMoreMenu != nil { reactionMoreMenu = nil }
                        cancelCodeDisclosure(reason: "emptyConversation")
                        codeDisclosureStore.removeAll()
                        cancelAutomaticReasoningCollapseOwner(
                            reason: "emptyConversation"
                        )
                        let conversationID = model.selectedConversationID
                        // Empty content owns the positioning reset even though
                        // the native surface stays mounted. Retire work from
                        // the preceding transcript before seeding its state.
                        userScrollIdleTask?.cancel()
                        userScrollIdleTask = nil
                        streamingTailRecoveryTask?.cancel()
                        streamingTailRecoveryTask = nil
                        let pendingSendBecameOrphaned: Bool
                        if let pendingRequest =
                            model.pendingUserMessageSendPositionRequest,
                           pendingRequest.conversationID == conversationID {
                            pendingSendBecameOrphaned = !model.messages.contains {
                                $0.id == pendingRequest.messageID
                            }
                        } else {
                            pendingSendBecameOrphaned = false
                        }
                        cancelUserMessageSendPositioning(
                            consumingPendingRequest: pendingSendBecameOrphaned
                        )
                        conversationReturnTask?.cancel()
                        conversationReturnTask = nil
                        keyboardViewportPinTask?.cancel()
                        keyboardViewportPinTask = nil
                        pendingKeyboardViewportPin = nil
                        navigationScrollTask?.cancel()
                        navigationScrollTask = nil
                        navigationRequest = nil
                        cancelPendingMessageNavigation()
                        invalidateKeyboardDismissalTransition()
                        keyboardBottomFollowIntent = false
                        isNativeVerticalScrollMotionArmed = false
                        isNativeScrollPhaseActive = false
                        newConversationFirstMessageID = conversationID
                        newConversationFollowSuppressionID = conversationID
                        // There are no message rows to follow. Seed the facts
                        // here so they cannot leak from the previous content.
                        isUserScrollActive = false
                        autoFollowEngaged = allowsConversationAutoFollow
                        lastKnownNearBottom = true
                        lastMeasuredNearBottom = true
                        lastMeasuredAtBottom = true
                        isQuickReturnToBottomVisible = false
                        model.finishConversationBottomReturn(for: conversationID)
                        onConversationContentReady(conversationID)
                    }
                    .onTapGesture {
                        dismissKeyboard()
                    }
                    // Own the complete empty-conversation lifecycle, including
                    // the initialization and content-ready acknowledgement
                    // above. Empty-to-empty switches otherwise keep the outer
                    // appearance modifier alive and leave drawer close waiting.
                    .id(model.selectedConversationID)
            }
        }
        .modifier(
            // Keep the system bar's identity across empty-to-message changes.
            // The scroll view and bar are ready before keyboard dismissal.
            RegisteredChatScrollHeader(
                topSafeAreaInset: topSafeAreaInset,
                onOpenDrawer: onOpenDrawer
            )
        )
        .overlay(alignment: .bottom) {
            measuredComposer
                .allowsHitTesting(model.messageSelection == nil)
                .accessibilityHidden(model.messageSelection != nil)
        }
        .modifier(ComposerGeometryPresentation(
            geometry: composerGeometry,
            additionalMessageClearance: composerMessageClearance
        ))
        .overlay(alignment: .bottom) {
            DrawerAwareQuickReturnToBottom(
                baseVisible: model.messageSelection == nil && shouldShowQuickReturnToBottomIgnoringDrawer,
                composerGeometry: composerGeometry,
                onReturnToBottom: requestQuickReturnToBottom
            )
        }
        // Keep these controls out of the transcript ScrollView's interaction
        // subtree. A real Button can then receive the first tap while native
        // inertia is still moving, instead of donating that touch only to stop.
        .overlay(alignment: .bottomTrailing) {
            MessageNavigationPanel(
                onTop: { requestMessageNavigation(.top) },
                onPrevious: { requestMessageNavigation(.previousUserMessage) },
                onNext: { requestMessageNavigation(.nextUserMessage) },
                onBottom: { requestMessageNavigation(.bottom) }
            )
            .padding(.trailing, 8)
            .modifier(ComposerOverlayPadding(geometry: composerGeometry, additional: 8))
            // Scope the transition to this small leaf. Applying animation to
            // ChatView itself makes drawer-close and conversation-bottom reset
            // join the same transaction, which was 4472's switch regression.
            .modifier(
                DrawerAwareMessageNavigationPanelVisibility(
                    baseVisibility: { model.messageSelection == nil && shouldShowNavigationPanelIgnoringDrawer },
                    onHidden: cancelPendingMessageNavigation
                )
            )
        }
        .overlay(alignment: .bottom) {
            if let selection = model.messageSelection, selection.conversationID == model.selectedConversationID {
                MessageSelectionBar(selection: selection) {
                    model.messageSelection = nil
                }
            }
        }
        .overlay {
            // Only install the positioning container while a picker is visible.
            if let presentation = reactionPicker,
               let message = model.messages.first(where: { $0.id == presentation.messageID }) {
                MessageReactionPickerOverlay(
                    presentation: presentation,
                    message: message,
                    selectedReaction: message.reactions.userReaction,
                    onSelect: { reaction in
                        model.performCardHaptic()
                        let next = message.reactions.userReaction == reaction ? nil : reaction
                        model.setMessageUserReaction(message.id, reaction: next)
                    },
                    onMenuAction: { action in
                        guard reactionPicker?.id == presentation.id else { return }
                        performMessageMenuAction(action, for: message)
                    },
                    onMoreRequested: { location in
                        guard reactionPicker?.id == presentation.id else { return }
                        reactionMoreMenu = MessageReactionPickerPresentation(messageID: message.id, globalLocation: location)
                    },
                    onDismiss: {
                        guard reactionPicker?.id == presentation.id else { return }
                        reactionPicker = nil
                    }
                )
                .id(presentation.id)
            }
            if let presentation = reactionMoreMenu,
               let message = model.messages.first(where: { $0.id == presentation.messageID }) {
                GeometryReader { proxy in
                    let frame = proxy.frame(in: .global)
                    NativeMessageMenuButton(
                        items: { messageMenuItems(message, model: model) },
                        allowsPresentation: { DrawerInlineActionTapGate.allowsAction },
                        onSelect: { performMessageMenuAction($0, for: message) },
                        pointSize: 17, tintColor: .label,
                        accessibilityLabel: L10n.lookup("更多消息操作"),
                        showsGlyph: false,
                        presentationAnchor: reactionMoreMenuAnchor,
                        onDismiss: {
                            if reactionMoreMenu?.id == presentation.id { reactionMoreMenu = nil }
                        }
                    )
                    .frame(width: 35, height: 42)
                    .position(x: presentation.globalLocation.x - frame.minX,
                              y: presentation.globalLocation.y - frame.minY)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                    .onAppear { reactionMoreMenuAnchor.present() }
                }
                .id(presentation.id)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillChangeFrameNotification)) { notification in
            guard !layoutMetrics.messageEditorOwnsKeyboard else { return }
            guard let overlap = keyboardBottomOverlap(notification) else { return }
            let isOpening = overlap.end > overlap.begin + 0.5
            updateKeyboardAnimationTiming(from: notification, isOpening: isOpening)
            if isOpening {
                isComposerKeyboardPresented = true
                cancelCodeDisclosure(reason: "keyboardWillChangeFrame")
                cancelAutomaticReasoningCollapseOwner(
                    reason: "keyboardWillChangeFrame"
                )
                ChatBottomTrace.beginKeyboardCycleIfNeeded()
            }
            ChatBottomTrace.log(
                "KEYBOARD_CHANGE branch=\(isOpening ? "opening" : "ignored")"
                    + " \(keyboardNotificationTrace(notification)) "
                    + chatBottomTraceState
            )
            guard isOpening else { return }
            requestKeyboardViewportPin(allowsFocusPending: true)
        }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillShowNotification)) { notification in
            guard !layoutMetrics.messageEditorOwnsKeyboard else { return }
            guard let overlap = keyboardBottomOverlap(notification) else { return }
            isComposerKeyboardPresented = true
            guard overlap.end > 0 else { return }
            cancelCodeDisclosure(reason: "keyboardWillShow")
            cancelAutomaticReasoningCollapseOwner(reason: "keyboardWillShow")
            updateKeyboardAnimationTiming(from: notification, isOpening: overlap.end > overlap.begin + 0.5)
            ChatBottomTrace.beginKeyboardCycleIfNeeded()
            ChatBottomTrace.log(
                "KEYBOARD_SHOW \(keyboardNotificationTrace(notification)) "
                    + chatBottomTraceState
            )
            requestKeyboardViewportPin(allowsFocusPending: true)
        }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardDidShowNotification)) { notification in
            guard !layoutMetrics.messageEditorOwnsKeyboard else { return }
            isComposerKeyboardPresented = true
            ChatBottomTrace.log(
                "KEYBOARD_DID_SHOW \(keyboardNotificationTrace(notification)) "
                    + chatBottomTraceState
            )
        }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillHideNotification)) { notification in
            cancelCodeDisclosure(reason: "keyboardWillHide")
            cancelAutomaticReasoningCollapseOwner(reason: "keyboardWillHide")
            updateKeyboardAnimationTiming(from: notification)
            ChatBottomTrace.log(
                "KEYBOARD_WILL_HIDE \(keyboardNotificationTrace(notification)) "
                    + chatBottomTraceState
            )
            // Opening retries and ordinary layout corrections must not cross
            // into the dismissal. Either can submit a disabled bottom command
            // a few frames after the animated geometry recovery starts.
            if !isKeyboardDismissalTransition,
               keyboardViewportPinTask != nil {
                ChatBottomTrace.log("KEYBOARD_TASK_CANCEL source=willHideOpening " + chatBottomTraceState)
                keyboardViewportPinTask?.cancel()
                keyboardViewportPinTask = nil
            }
            let pendingOpenWasBottomIntent = pendingKeyboardViewportPin.map {
                $0.anchorID == currentConversationBottomAnchorID
                    && pendingKeyboardViewportPinHasReachedBottom($0)
            } ?? false
            pendingKeyboardViewportPin = nil
            requestKeyboardDismissalViewportPin(
                notification,
                pendingOpenWasBottomIntent: pendingOpenWasBottomIntent
            )
        }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardDidHideNotification)) { notification in
            isComposerKeyboardPresented = false
            ChatBottomTrace.log(
                "KEYBOARD_DID_HIDE \(keyboardNotificationTrace(notification)) "
                    + chatBottomTraceState
            )
            ChatBottomTrace.finishKeyboardCycleIfNeeded()
        }
        .onChange(of: model.isComposerFocused) { _, isFocused in
            cancelCodeDisclosure(reason: "composerFocusChanged")
            cancelAutomaticReasoningCollapseOwner(
                reason: "composerFocusChanged"
            )
            invalidateVersionReplacement(reason: "composerFocusChanged")
            guard isFocused else {
                if pendingKeyboardViewportPin?.anchorID == currentConversationBottomAnchorID {
                    // FocusState can resign before UIKit posts willHide. Preserve
                    // the bottom-bound intent independently, then invalidate the
                    // open token so it can never commit after the keyboard closes.
                    keyboardBottomFollowIntent = pendingKeyboardViewportPin.map {
                        pendingKeyboardViewportPinHasReachedBottom($0)
                    } ?? false
                    pendingKeyboardViewportPin = nil
                    ChatBottomTrace.log(
                        "KEYBOARD_FOCUS_RESIGN_TRANSFER accepted=\(keyboardBottomFollowIntent) "
                            + chatBottomTraceState
                    )
                }
                return
            }
            cancelMessageTargetNavigationForUserInteraction()
            // Consume the revision-scoped pre-transition token from the
            // authoritative focus transition so the first presentation follows.
            requestKeyboardViewportPin()
        }
        .onDisappear {
            layoutMetrics.messageEditorOwnsKeyboard = false
            reactionMoreMenu = nil
            cancelCodeDisclosure(reason: "viewDisappeared")
            messageViewportTransitionCoordinator.cancelAll(
                reason: "viewDisappeared"
            )
            cancelAutomaticReasoningCollapseOwner(reason: "viewDisappeared")
            invalidateVersionReplacement(reason: "viewDisappeared")
            keyboardUnifiedSendHandoff = nil
            userScrollIdleTask?.cancel()
            streamingTailRecoveryTask?.cancel()
            if let gate = model.sendPresentationGate {
                model.releaseSendPresentationGate(gate.requestID)
            }
            cancelUserMessageSendPositioning(consumingPendingRequest: false)
            keyboardViewportPinTask?.cancel()
            pendingKeyboardViewportPin = nil
            cancelKeyboardNativeSettleWatcher()
            isNativeScrollPhaseActive = false
            streamingFollowTouchPauseAnchorID = nil
            navigationScrollTask?.cancel()
            navigationScrollTask = nil
            navigationRequest = nil
            cancelPendingMessageNavigation()
            navigationAnchorMessageID = nil
            messageTargetNavigationTask?.cancel()
            messageTargetNavigationTask = nil
            messageTargetCoordinatorRequestID = nil
            nativeReleasedMessageTargetRequestID = nil
            landedMessageTargetRequest = nil
            concreteFavoriteTargetMessageID = nil
            isComposerKeyboardPresented = false
            cancelMessageReplacementLanding()
            cancelConversationReturnPositioning()
            navigationHideTask?.cancel()
        }
        .onChange(of: model.selectedConversationID) { compressionSummaryItem = nil }
        .onChange(of: model.selectedConversationIsStreaming) { _, streaming in
            if streaming { model.messageSelection = nil }
        }
        .sheet(item: $compressionSummaryItem) { item in
            ContextSummarySheet(item: item)
                .environment(model)
                .tint(Color(uiColor: model.themeActionUIColor))
        }
        .sheet(item: $messageSheetPresentation, onDismiss: {
            layoutMetrics.messageEditorOwnsKeyboard = false
            if let draft = directEditDraft, !draft.isSending { model.endMessageEdit(draft) }
            directEditDraft = nil
        }) { presentation in
            messageSheetContent(presentation)
        }
        .alert(
            messageDeletionConfirmation?.title ?? L10n.lookup("删除消息"),
            isPresented: Binding(
                get: { messageDeletionConfirmation != nil },
                set: { if !$0 { messageDeletionConfirmation = nil } }
            ),
            presenting: messageDeletionConfirmation
        ) { confirmation in
            Button(L10n.lookup("取消"), role: .cancel) {}
            Button(confirmation.actionTitle, role: .destructive) {
                deleteMessagePreservingReadingPosition(
                    confirmation.message,
                    deletesAllVersions: confirmation.deletesAllVersions
                )
            }
        } message: { confirmation in
            Text(confirmation.explanation)
        }
        .alert(regenerationConfirmationMessage?.role == .user ? L10n.lookup("重新发送") : L10n.lookup("重新生成"), isPresented: Binding(
            get: { regenerationConfirmationMessage != nil },
            set: { isPresented in
                if !isPresented { regenerationConfirmationMessage = nil }
            }
        )) {
            Button(L10n.lookup("取消"), role: .cancel) {
                regenerationConfirmationMessage = nil
            }
            Button(regenerationConfirmationMessage?.role == .assistant ? L10n.lookup("重新生成") : L10n.lookup("重新发送")) {
                if let message = regenerationConfirmationMessage {
                    beginRegeneration(for: message)
                }
                regenerationConfirmationMessage = nil
            }
        } message: {
            if regenerationConfirmationMessage?.role == .user {
                Text(model.preferences.regenerateDeleteTrailingMessages
                     ? L10n.lookup("会删除这条消息后面的后续消息，然后重新发送。")
                     : L10n.lookup("会重新发送这条消息，后续消息会保留。"))
            } else {
                Text(model.preferences.regenerateDeleteTrailingMessages
                     ? L10n.lookup("会删除这条消息后面的后续消息，然后重新生成。")
                     : L10n.lookup("会基于这条消息重新生成一条新回复，后续消息会保留。"))
            }
        }
    }

    private var shouldShowNavigationPanelIgnoringDrawer: Bool {
        guard !model.messages.isEmpty,
              reactionPicker == nil,
              reactionMoreMenu == nil,
              messageSheetPresentation == nil else { return false }
        return switch model.preferences.mobileMessageNavButtonsMode {
        case .always: true
        case .scroll: showTransientNavigation || pendingNavigationRequest != nil
        case .simple: false
        case .never: false
        }
    }

    private var shouldShowQuickReturnToBottomIgnoringDrawer: Bool {
        guard model.preferences.mobileMessageNavButtonsMode == .simple,
              !model.messages.isEmpty,
              reactionPicker == nil,
              reactionMoreMenu == nil,
              messageSheetPresentation == nil else { return false }
        return model.hasLaterMessages || isQuickReturnToBottomVisible
    }

    private func requestQuickReturnToBottom() {
        // Keep the simple control visible while the existing navigation owner
        // loads a later window and lands. Exact latest-bottom geometry is the
        // only successful dismissal acknowledgement.
        isQuickReturnToBottomVisible = true
        requestMessageNavigation(.bottom)
    }

    @ViewBuilder
    private func messageSheetContent(
        _ presentation: MessageSheetPresentation
    ) -> some View {
        switch presentation.kind {
        case .details(let snapshot):
            MessageDetailsSheet(details: snapshot)
        case .share:
            ActivityShareSheet(items: [presentation.message.textForReading])
                .ignoresSafeArea()
        case .edit:
            if let draft = directEditDraft {
                MessageEditSheet(draft: draft) { shouldSend in
                    if shouldSend {
                        draft.isSending = true
                        ChatBottomTrace.log("EDIT_SEND_TAPPED")
                        DispatchQueue.main.async { submitMessageEdit(draft) }
                        return true
                    }
                    let saved = model.editMessage(draft.original.id, text: draft.text, attachments: draft.attachments) != nil
                    if saved { model.endMessageEdit(draft, saved: true) }
                    return saved
                }
                .onAppear { layoutMetrics.messageEditorOwnsKeyboard = true }
            }
        }
    }

    // Present follow-up UI from the chat, whose lifetime outlasts the native
    // menu. Menu content itself must not own sheets or confirmation alerts.
    private func performMessageMenuAction(_ action: MessageMenuAction, for message: ChatMessage) {
        guard let message = model.messages.first(where: { $0.id == message.id }) else { return }
        dismissKeyboard()
        model.performCardHaptic()
        switch action {
        case .details:
            messageSheetPresentation = MessageSheetPresentation(
                message: message,
                kind: .details(MessageDetailsSnapshot(message: message, providers: model.providers))
            )
        case .action(.deleteAllVersions):
            messageDeletionConfirmation = MessageDeletionConfirmation(
                message: message, deletesAllVersions: true,
                versionCount: messageMenuVersionCount(message, model: model)
            )
        case .action(.standard(let action)):
            switch action {
            case .selectMessages:
                guard model.messageSelection == nil, !model.selectedConversationIsStreaming,
                      model.selectedConversationID == message.conversationID,
                      DrawerInlineActionTapGate.allowsAction else { return }
                let eligible = model.selectableMessageIDs(in: message.conversationID)
                guard eligible.contains(message.id) else { return }
                reactionPicker = nil
                reactionMoreMenu = nil
                model.messageSelection = ChatMessageSelection(
                    conversationID: message.conversationID, eligible: eligible, initial: message.id
                )
            case .bookmark:
                model.toggleMessageBookmark(message.id)
            case .copy:
                UIPasteboard.general.string = message.textForReading
            case .share:
                messageSheetPresentation = MessageSheetPresentation(message: message, kind: .share)
            case .branch:
                model.branchConversation(at: message.id)
            case .edit:
                if message.isPendingUserSend == true { model.pauseUserBatch(for: message.conversationID) }
                directEditDraft = model.beginMessageEdit(message)
                messageSheetPresentation = MessageSheetPresentation(message: message, kind: .edit)
            case .regenerate:
                requestRegeneration(for: message)
            case .delete:
                messageDeletionConfirmation = MessageDeletionConfirmation(
                    message: message, deletesAllVersions: false,
                    versionCount: messageMenuVersionCount(message, model: model)
                )
            }
        }
    }

    private var hasActiveKeyboardDismissalWork: Bool {
        keyboardNativeSettleTask != nil
            || isKeyboardDismissalTransition
            || isKeyboardDismissalGeometryRecoveryActive
            || keyboardDismissalViewportPinRequest != nil
            || keyboardDismissalAnimationDuration != nil
            || keyboardViewportPinAllowsUnfocused
            || pendingKeyboardDismissalDeadline != nil
            || keyboardScrollActivityIgnoreUntil > Date()
    }

    /// The ordinary keyboard-closed, navigation-idle drawer path has nothing
    /// to cancel. Avoid replaying a long series of nil/false writes at the
    /// semantic handoff; if any real owner exists, the established cleanup
    /// below still runs in full.
    private var hasActiveDrawerOpeningCleanupWork: Bool {
        automaticReasoningCollapseAuthorization != nil
            || automaticReasoningExpandedCheckpoint != nil
            || automaticReasoningCollapseRearmRequest != nil
            || automaticReasoningCollapseOwner != nil
            || messageViewportTransitionCoordinator.hasActiveWork
            || landedMessageTargetRequest != nil
            || concreteFavoriteTargetMessageID != nil
            || messageTargetNavigationTask != nil
            || messageTargetCoordinatorRequestID != nil
            || nativeReleasedMessageTargetRequestID != nil
            || selectedMessageTargetNavigationRequest != nil
            || messageReplacementLandingTask != nil
            || messageReplacementRequest != nil
            || userMessageSendPositionTask != nil
            || activeUserMessageSendPositionRequestID != nil
            || activeUserMessageSendPositionTaskID != nil
            || sendPositionNativeReleaseRequest != nil
            || acknowledgedSendPositionNativeRelease != nil
            || keyboardUnifiedSendHandoff != nil
            || model.pendingUserMessageSendPositionRequest?.conversationID
                == model.selectedConversationID
            || pendingKeyboardViewportPin != nil
            || navigationRequest != nil
            || navigationScrollTask != nil
            || pendingNavigationRequest != nil
            || pendingNavigationPromotionTask != nil
            || navigationAnchorMessageID != nil
            || isNativeVerticalScrollMotionArmed
            || isNativeScrollPhaseActive
            || conversationReturnTask != nil
            || keyboardViewportPinTask != nil
            || hasActiveKeyboardDismissalWork
            || keyboardBottomFollowIntent
    }

    private var currentConversationPositionRequest: ConversationPositionRequestKey {
        ConversationPositionRequestKey(
            conversationID: model.selectedConversationID,
            request: model.conversationBottomReturnRequest
        )
    }

    private var currentConversationBottomAnchorID: ConversationBottomAnchorID {
        ConversationBottomAnchorID(
            positionRequest: currentConversationPositionRequest,
            messageIDs: model.transcriptMessageIDs
        )
    }

    private var currentChatViewportSessionID: ChatViewportSessionID {
        ChatViewportSessionID(
            conversationID: model.selectedConversationID,
            positionRequest: model.conversationBottomReturnRequest
        )
    }

    private var isCodeDisclosureInProgress: Bool {
        messageReplacementRequest?.codeDisclosure != nil
    }

    private var activeCodeLayoutRequestID: UUID? {
        guard let request = messageReplacementRequest,
              request.didCommit, request.codeDisclosure != nil else { return nil }
        return request.id
    }

    private func isUnarmedNativeControlTap(_ scrollView: UIScrollView) -> Bool {
        let pan = scrollView.panGestureRecognizer
        return !isVerticalScrollGestureActive && !isNativeVerticalScrollMotionArmed
            && !scrollView.isDragging && !scrollView.isDecelerating
            && !isNativeScrollAnimating(scrollView)
            && pan.numberOfTouches <= 1
            && pan.state != .began && pan.state != .changed
    }

    private var hasContentMutationScrollPhaseOwner: Bool {
        guard isNativeScrollPhaseActive else { return false }
        // A code button activates before its touch-up idle event is published.
        // That unarmed control tap is the edit request, not a competing pan.
        guard nativeTranscriptDriver.phase == .tracking,
              let scrollView = chatScrollViewBox.scrollView else { return true }
        return !isUnarmedNativeControlTap(scrollView)
    }

    private var hasContentMutationCompetingOwner: Bool {
        automaticReasoningCollapseOwner != nil
            || messageViewportTransitionCoordinator.hasActiveWork
            || messageReplacementLandingTask != nil
            || messageReplacementRequest != nil
            || userMessageSendPositionTask != nil
            || activeUserMessageSendPositionRequestID != nil
            || activeUserMessageSendPositionTaskID != nil
            || conversationReturnTask != nil
            || navigationRequest != nil
            || navigationScrollTask != nil
            || pendingNavigationRequest != nil
            || pendingNavigationPromotionTask != nil
            || messageTargetNavigationTask != nil
            || isMessageTargetNavigationOwned
            || pendingKeyboardViewportPin != nil
            || keyboardViewportPinTask != nil
            || keyboardNativeSettleTask != nil
            || pendingKeyboardDismissalDeadline != nil
            || isKeyboardDismissalTransition
            || isKeyboardDismissalGeometryRecoveryActive
            || keyboardDismissalViewportPinRequest != nil
            || model.isDrawerPresented
            || model.isCompressingContext
            || isPositioningCurrentConversation
            || isVerticalScrollGestureActive
            || isNativeVerticalScrollMotionArmed
            || hasContentMutationScrollPhaseOwner
    }

    @MainActor
    private func acknowledgeCodeDisclosureLayout(
        _ frames: [UUID: CGRect], using scrollProxy: ChatTranscriptProxy
    ) {
        guard let request = messageReplacementRequest,
              request.didCommit,
              let change = request.codeDisclosure,
              change.state.layoutRequestID == request.id,
              let frame = frames[request.id],
              frame.minX.isFinite, frame.minY.isFinite,
              frame.width.isFinite, frame.height.isFinite,
              frame.width > 0, frame.height > 0 else { return }
        if request.codeLayoutSize != frame.size {
            messageReplacementRequest?.codeLayoutSize = frame.size
        }
        advanceMessageReplacementIfReady(using: scrollProxy)
        finishMessageReplacementIfReady()
    }

    @MainActor
    private func beginCodeDisclosure(_ change: CodeDisclosureChange) {
        let previous = messageReplacementRequest
        cancelCodeDisclosure(reason: "supersededByUserDisclosure")
        guard change.scope.conversationID == model.selectedConversationID,
              let message = model.messages.first(where: { $0.id == change.scope.messageID }),
              !hasContentMutationCompetingOwner,
              let scrollView = chatScrollViewBox.scrollView,
              scrollView.window != nil, scrollView.bounds.height > 0,
              !messageReplacementLandingWasInterrupted(
                  scrollView, expectedScrollViewIdentity: ObjectIdentifier(scrollView),
                  allowsInitiatingControlTap: true
              ),
              let frame = change.state.anchor.frameInWindow(matching: scrollView) else {
            ChatBottomTrace.log("CODE_DISCLOSURE_DROP reason=notReady")
            return
        }
        clearAutomaticReasoningCollapseAuthorization(reason: "codeDisclosure")
        let inherited = previous.flatMap { pending -> MessageReplacementViewportRequest? in
            guard let oldChange = pending.codeDisclosure,
                  oldChange.scope == change.scope, oldChange.blockID == change.blockID,
                  pending.scrollViewIdentity == ObjectIdentifier(scrollView),
                  (pending.landingAnchorID ?? pending.sourceAnchorID)
                    == currentConversationBottomAnchorID else { return nil }
            return pending
        }
        let atBottom = inherited?.sourceWasAtBottom
            ?? (refreshMeasuredBottomStateFromUIKit().isAtBottom
                && !model.hasLaterMessages && hasCurrentConcreteLatestBottomContent)
        let sourceEdgeY: CGFloat
        if let inherited, case .codeDisclosure(_, let oldChange, let edgeY) = inherited.edit,
           oldChange.edge == change.edge {
            sourceEdgeY = edgeY
        } else {
            sourceEdgeY = change.edge.position(in: frame)
        }
        var request = MessageReplacementViewportRequest(
            id: UUID(),
            edit: .codeDisclosure(message, change: change, anchorY: sourceEdgeY),
            sourceAnchorID: currentConversationBottomAnchorID,
            scrollViewIdentity: ObjectIdentifier(scrollView),
            readingAnchorID: message.id, readingAnchorMinY: nil, precedingUserID: nil,
            sourceWasAutoFollowEngaged: inherited?.sourceWasAutoFollowEngaged ?? autoFollowEngaged,
            sourceWasAtBottom: atBottom
        )
        request.keepsExactBottom = atBottom
        if let streamingID = model.activeStreamingMessageID(for: message.conversationID) {
            request.streamingMessage = previous?.streamingMessage.flatMap {
                $0.id == streamingID ? $0 : nil
            } ?? model.messages.first { $0.id == streamingID }
        }
        if let streaming = request.streamingMessage {
            model.setStreamingTextDisplaySuspended(
                conversationID: streaming.conversationID, messageID: streaming.id,
                owner: .codeDisclosure(request.id), suspended: true
            )
        }
        prepareForMessageReplacementLanding()
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            change.state.prepare(request.id, expanded: change.expanded)
            messageReplacementRequest = request
        }
        ChatBottomTrace.log("CODE_DISCLOSURE_BEGIN request=\(ChatBottomTrace.shortID(request.id))"
            + " message=\(ChatBottomTrace.shortID(message.id)) block=\(change.blockID)"
            + " expanded=\(change.expanded) edge=\(change.edge.rawValue)"
            + " bottom=\(atBottom) " + chatBottomTraceState)
    }

    @MainActor
    private func cancelCodeDisclosure(reason: String) {
        guard isCodeDisclosureInProgress else { return }
        ChatBottomTrace.log("CODE_DISCLOSURE_CANCEL reason=\(reason)")
        cancelMessageReplacementLanding()
    }

    private func messagesForCodeDisclosureLayout(_ messages: [ChatMessage]) -> [ChatMessage] {
        guard let held = messageReplacementRequest?.streamingMessage,
              let index = messages.firstIndex(where: {
                  $0.id == held.id && $0.conversationID == held.conversationID
              }) else { return messages }
        var visible = messages
        visible[index] = held
        return visible
    }

    private func releaseCodeDisclosureDisplay(_ request: MessageReplacementViewportRequest) {
        guard let streaming = request.streamingMessage else { return }
        model.setStreamingTextDisplaySuspended(
            conversationID: streaming.conversationID, messageID: streaming.id,
            owner: .codeDisclosure(request.id), suspended: false
        )
    }

    private func conversationMessageHostID(
        for messageID: UUID
    ) -> ConversationMessageHostID {
        .message(messageID)
    }

    private var isVersionReplacementInProgress: Bool {
        messageReplacementRequest?.replacementMessage != nil
    }

    private func invalidateVersionReplacement(reason: String) {
        guard isVersionReplacementInProgress else { return }
        cancelMessageReplacementLanding()
    }

    private func beginVersionReplacement(from oldMessage: ChatMessage, to newMessage: ChatMessage) {
        guard oldMessage.id != newMessage.id,
              oldMessage.conversationID == model.selectedConversationID,
              newMessage.conversationID == oldMessage.conversationID,
              newMessage.versionGroupKey == oldMessage.versionGroupKey,
              model.versions(for: oldMessage.id).contains(where: { $0.id == newMessage.id }) else { return }
        let previous = messageReplacementRequest
        cancelMessageReplacementLanding()
        cancelMessageTargetNavigationForUserInteraction()
        cancelPendingMessageNavigation()
        navigationScrollTask?.cancel()
        navigationScrollTask = nil
        navigationRequest = nil
        cancelConversationReturnPositioning()
        guard let sourceMessage = model.messages.first(where: { $0.versionGroupKey == oldMessage.versionGroupKey }),
              sourceMessage.id != newMessage.id else { return }
        let sourceAnchorID = currentConversationBottomAnchorID
        guard let scrollView = chatScrollViewBox.scrollView,
              scrollView.window != nil,
              scrollView.bounds.height > 0 else {
            model.selectVersion(newMessage.version, for: sourceMessage.id)
            return
        }
        let sourceFrame = validConcreteMessageFrame(sourceMessage.id, anchorID: sourceAnchorID)
        let inherited = previous.flatMap { pending in
            pending.replacementMessage != nil
                && pending.message.conversationID == sourceMessage.conversationID
                && pending.message.versionGroupKey == sourceMessage.versionGroupKey
                && pending.scrollViewIdentity == ObjectIdentifier(scrollView)
                ? pending : nil
        }
        let atBottom = inherited?.sourceWasAtBottom ?? (currentUIKitBottomState?.isAtBottom == true)
        let keepBottom = sourceMessage.role == .assistant && sourceAnchorID.messageIDs.last == sourceMessage.id
            && !model.hasLaterMessages && atBottom
        var request = MessageReplacementViewportRequest(
            id: UUID(), edit: .replacement(sourceMessage, with: newMessage),
            sourceAnchorID: sourceAnchorID, scrollViewIdentity: ObjectIdentifier(scrollView),
            readingAnchorID: newMessage.id, readingAnchorMinY: nil, precedingUserID: nil,
            sourceWasAutoFollowEngaged: inherited?.sourceWasAutoFollowEngaged ?? autoFollowEngaged,
            sourceWasAtBottom: atBottom
        )
        request.keepsExactBottom = keepBottom
        request.readingAnchorMaxY = inherited?.readingAnchorMaxY ?? sourceFrame.map {
            min(max(1, $0.maxY), max(1, nativeViewportHeight - composerBottomClearance))
        }
        prepareForMessageReplacementLanding()
        messageReplacementRequest = request
        ChatBottomTrace.log("VERSION_REPLACEMENT_BEGIN request=\(ChatBottomTrace.shortID(request.id))"
            + " old=\(ChatBottomTrace.shortID(sourceMessage.id)) new=\(ChatBottomTrace.shortID(newMessage.id))"
            + " mode=\(keepBottom ? "bottom" : "reading")"
            + " edgeY=\(request.readingAnchorMaxY.map { String(format: "%.1f", $0) } ?? "nil") "
            + chatBottomTraceState)
    }

    private func schedulePendingMessageTargetNavigation() {
        guard let targetRequest = selectedMessageTargetNavigationRequest else {
            return
        }
        if messageTargetCoordinatorRequestID == targetRequest.id,
           messageTargetNavigationTask != nil {
            return
        }

        // The target row, rather than the bottom edge, owns this selection.
        // Revoke bottom-follow immediately while the favorites sheet and drawer
        // finish releasing their interaction ownership.
        cancelCodeDisclosure(reason: "messageTargetNavigation")
        landedMessageTargetRequest = nil
        if isCoveredFavoriteTargetRequest(targetRequest) {
            concreteFavoriteTargetMessageID = targetRequest.messageID
            ChatBottomTrace.log(
                "FAVORITE_TARGET_CONCRETE_ARMED"
                    + " request=\(ChatBottomTrace.shortID(targetRequest.id))"
                    + " message=\(ChatBottomTrace.shortID(targetRequest.messageID)) "
                    + chatBottomTraceState
            )
        } else {
            concreteFavoriteTargetMessageID = nil
        }
        prepareMessageNavigation(for: .message(targetRequest.messageID))

        messageTargetNavigationTask?.cancel()
        messageTargetCoordinatorRequestID = targetRequest.id
        messageTargetNavigationTask = Task { @MainActor in
            var poll = 0
            var submittedAttempts = 0
            let startedAt = ProcessInfo.processInfo.systemUptime
            defer {
                if messageTargetCoordinatorRequestID == targetRequest.id {
                    messageTargetCoordinatorRequestID = nil
                    messageTargetNavigationTask = nil
                }
            }
            while true {
                if poll == 0 {
                    await awaitNextMainQueueTurn()
                } else {
                    try? await Task.sleep(
                        for: .milliseconds(poll < 240 ? 16 : 50)
                    )
                }
                poll += 1
                guard !Task.isCancelled,
                      model.pendingMessageTargetNavigationRequest == targetRequest else {
                    return
                }
                guard ProcessInfo.processInfo.systemUptime - startedAt < 20 else {
                    ChatBottomTrace.log(
                        "MESSAGE_TARGET_FAIL_CLOSED reason=coordinatorTimeout"
                            + " attempts=\(submittedAttempts)"
                            + " request=\(ChatBottomTrace.shortID(targetRequest.id))"
                            + " message=\(ChatBottomTrace.shortID(targetRequest.messageID)) "
                            + chatBottomTraceState
                    )
                    if failOpenCoveredFavoriteTargetNavigation(
                        targetRequest,
                        reason: "coordinatorTimeout"
                    ) {
                        return
                    }
                    return
                }
                guard targetRequest.conversationID == model.selectedConversationID,
                      targetRequest.conversationPositionRequest
                        == model.conversationBottomReturnRequest else {
                    model.consumeMessageTargetNavigationRequest(targetRequest.id)
                    return
                }
                guard !model.isFavoritesPresented,
                      !model.isDrawerPresented,
                      DrawerInlineActionTapGate.allowsAction,
                      model.messages.contains(where: {
                          $0.id == targetRequest.messageID
                      }) else {
                    continue
                }

                if                    nativeReleasedMessageTargetRequestID != targetRequest.id {
                    continue
                }
                if isMessageTargetAttemptInFlight(targetRequest) {
                    continue
                }
                guard submittedAttempts < 3 else {
                    ChatBottomTrace.log(
                        "MESSAGE_TARGET_FAIL_CLOSED reason=attemptLimit"
                            + " attempts=\(submittedAttempts)"
                            + " request=\(ChatBottomTrace.shortID(targetRequest.id))"
                            + " message=\(ChatBottomTrace.shortID(targetRequest.messageID)) "
                            + chatBottomTraceState
                    )
                    if failOpenCoveredFavoriteTargetNavigation(
                        targetRequest,
                        reason: "attemptLimit"
                    ) {
                        return
                    }
                    return
                }
                submittedAttempts += 1
                ensureCoveredMessageTargetTransition(for: targetRequest)
                requestMessageNavigation(.message(targetRequest.messageID))
            }
        }
    }

    private func ensureCoveredMessageTargetTransition(
        for targetRequest: MessageTargetNavigationRequest
    ) {
        guard targetRequest.usesCoveredViewportTransition,
              targetRequest.regenerationSourceMessageID == nil,
              activatedCoveredMessageTargetRequestID != targetRequest.id,
              !messageViewportTransitionCoordinator.owns(
                  requestID: targetRequest.id
              ),
              let token = messageViewportTransitionCoordinator
                .activate(
                    from: chatScrollViewBox.scrollView,
                    coveringWith: model.themeSurfaceUIColor
                ) else {
            return
        }
        activatedCoveredMessageTargetRequestID = targetRequest.id
        messageViewportTransitionCoordinator.bind(
            token,
            to: targetRequest.id
        )
    }

    private func isCoveredFavoriteTargetRequest(
        _ targetRequest: MessageTargetNavigationRequest
    ) -> Bool {
        targetRequest.usesCoveredViewportTransition
            && targetRequest.regenerationSourceMessageID == nil
    }

    /// A failed covered favorite must become a normal browsable conversation,
    /// never a request-owned partial window that waits for unrelated UI input.
    @discardableResult
    private func failOpenCoveredFavoriteTargetNavigation(
        _ targetRequest: MessageTargetNavigationRequest,
        reason: String
    ) -> Bool {
        guard isCoveredFavoriteTargetRequest(targetRequest) else { return false }

        if let action = navigationRequest?.action,
           case let .message(messageID) = action,
           messageID == targetRequest.messageID {
            navigationScrollTask?.cancel()
            navigationScrollTask = nil
            navigationRequest = nil
        }
        if let action = pendingNavigationRequest?.action,
           case let .message(messageID) = action,
           messageID == targetRequest.messageID {
            cancelPendingMessageNavigation()
        }
        nativeReleasedMessageTargetRequestID = nil
        concreteFavoriteTargetMessageID = nil
        landedMessageTargetRequest = nil
        model.consumeMessageTargetNavigationRequest(targetRequest.id)
        messageViewportTransitionCoordinator.reveal(
            requestID: targetRequest.id,
            reason: "favoriteTargetFailed"
        )
        ChatBottomTrace.log(
            "FAVORITE_TARGET_OWNERSHIP_RELEASED"
                + " outcome=failure"
                + " reason=\(reason)"
                + " request=\(ChatBottomTrace.shortID(targetRequest.id))"
                + " message=\(ChatBottomTrace.shortID(targetRequest.messageID)) "
                + chatBottomTraceState
        )
        return true
    }

    private func isMessageTargetAttemptInFlight(
        _ targetRequest: MessageTargetNavigationRequest
    ) -> Bool {
        func matches(_ request: MessageNavigationRequest?) -> Bool {
            guard let request,
                  request.positionRequest.conversationID
                    == targetRequest.conversationID,
                  request.positionRequest.request
                    == targetRequest.conversationPositionRequest,
                  case let .message(messageID) = request.action else {
                return false
            }
            return messageID == targetRequest.messageID
        }
        return matches(navigationRequest) || matches(pendingNavigationRequest)
    }

    private func acknowledgeMessageTargetPositionRelease(
        _ anchorID: ConversationBottomAnchorID,
        _ requestID: UUID
    ) {
        guard let targetRequest = selectedMessageTargetNavigationRequest,
              targetRequest.id == requestID,
              anchorID.positionRequest == currentConversationPositionRequest else {
            return
        }
        nativeReleasedMessageTargetRequestID = requestID
        ChatBottomTrace.log(
            "MESSAGE_TARGET_BOTTOM_POSITION_RELEASED"
                + " request=\(ChatBottomTrace.shortID(requestID))"
                + " message=\(ChatBottomTrace.shortID(targetRequest.messageID)) "
                + chatBottomTraceState
        )
    }

    private func acknowledgeEdgeNavigationPositionRelease(
        _ anchorID: ConversationBottomAnchorID,
        _ releaseID: EdgeNavigationNativeReleaseID,
        using scrollProxy: ChatTranscriptProxy
    ) {
        guard anchorID == releaseID.sourceAnchorID,
              currentConversationBottomAnchorID == releaseID.sourceAnchorID,
              currentConversationPositionRequest == releaseID.positionRequest,
              navigationScrollTask == nil,
              let request = navigationRequest,
              request.sequence == releaseID.sequence,
              request.positionRequest == releaseID.positionRequest else {
            return
        }
        ChatBottomTrace.log(
            "EDGE_NAVIGATION_POSITION_RELEASED"
                + " sequence=\(releaseID.sequence)"
                + " action=\(request.action) "
                + chatBottomTraceState
        )
        switch request.action {
        case .top:
            scrollToTop(request: request)
        case .bottom:
            scrollToBottom(using: scrollProxy, request: request)
        default:
            return
        }
    }

    private func acknowledgeSendPositionRelease(
        _ anchorID: ConversationBottomAnchorID,
        _ releaseID: SendPositionNativeReleaseID,
        using scrollProxy: ChatTranscriptProxy
    ) {
        guard sendPositionNativeReleaseRequest == releaseID,
              anchorID == releaseID.sourceAnchorID,
              currentConversationBottomAnchorID == releaseID.sourceAnchorID,
              let request = model.pendingUserMessageSendPositionRequest,
              request.id == releaseID.requestID,
              request.conversationID == model.selectedConversationID else {
            return
        }
        acknowledgedSendPositionNativeRelease = releaseID
        ChatBottomTrace.log(
            "SEND_POSITION_NATIVE_RELEASED"
                + " request=\(ChatBottomTrace.shortID(releaseID.requestID)) "
                + chatBottomTraceState
        )
        scheduleUserMessageSendPositioning(request, using: scrollProxy)
    }

    private func cancelMessageTargetNavigationForUserInteraction() {
        messageViewportTransitionCoordinator.cancelAll(
            reason: "userInteraction"
        )
        landedMessageTargetRequest = nil
        concreteFavoriteTargetMessageID = nil
        messageTargetNavigationTask?.cancel()
        messageTargetNavigationTask = nil
        messageTargetCoordinatorRequestID = nil
        nativeReleasedMessageTargetRequestID = nil
        if let action = navigationRequest?.action,
           case .message = action {
            navigationScrollTask?.cancel()
            navigationScrollTask = nil
            navigationRequest = nil
        }
        if let action = pendingNavigationRequest?.action,
           case .message = action {
            cancelPendingMessageNavigation()
        }
        guard let targetRequest = selectedMessageTargetNavigationRequest else {
            return
        }
        model.consumeMessageTargetNavigationRequest(targetRequest.id)
        ChatBottomTrace.log(
            "MESSAGE_TARGET_CANCEL reason=userInteraction"
                + " request=\(ChatBottomTrace.shortID(targetRequest.id))"
                + " message=\(ChatBottomTrace.shortID(targetRequest.messageID)) "
                + chatBottomTraceState
        )
    }

    private func requestMessageNavigation(_ action: MessageNavigationAction) {
        cancelMessageReplacementLanding()
        guard !model.isDrawerPresented,
              DrawerInlineActionTapGate.allowsAction else { return }
        let positionRequest = currentConversationPositionRequest
        if action == .bottom {
            if let turn = model.heldReadingTurn,
               nativeTranscriptDriver.readingReturnTarget(for: turn.firstMessageID) == nil {
                model.followReadingTurn(turn.firstMessageID)
            }
            // Resume while the live tail is still below the viewport. The
            // established bottom-navigation owner then measures and lands on
            // the caught-up height without competing scroll writes.
            releaseOffscreenStreamingDisplayLease(
                reason: "bottomNavigation"
            )
        }
        if action == .top || action == .bottom {
            let activeIsSameEdge = navigationRequest.map {
                $0.positionRequest == positionRequest && $0.action == action
            } ?? false
            let pendingIsSameEdge = pendingNavigationRequest.map {
                $0.positionRequest == positionRequest && $0.action == action
            } ?? false
            guard !activeIsSameEdge, !pendingIsSameEdge else {
                keepNavigationVisibleBriefly()
                return
            }
        }
        cancelCodeDisclosure(reason: "navigation")
        cancelAutomaticReasoningCollapseOwner(reason: "navigation")
        if case .message = action {
            // The active favorite request owns this anchor until it is measured.
        } else {
            cancelMessageTargetNavigationForUserInteraction()
        }
        invalidateVersionReplacement(reason: "navigation")
        navigationScrollTask?.cancel()
        navigationScrollTask = nil
        navigationRequest = nil
        navigationRequestSequence &+= 1
        let request = MessageNavigationRequest(
            sequence: navigationRequestSequence,
            positionRequest: positionRequest,
            action: action
        )
        if action == .top || action == .bottom {
            // Direct edge navigation owns every writer from acceptance through
            // native semantic-position release and final landing.
            prepareMessageNavigation(for: action)
        }

        let scrollView = chatScrollViewBox.scrollView
        reconcileSwiftUIGestureWithNativeTouchStateIfNeeded(scrollView)
        let navigationTouchIsActive = navigationScrollHasActiveTouch(scrollView)
        let nativeScrollIsDragging = scrollView?.isDragging ?? false
        let nativeScrollIsDecelerating = scrollView?.isDecelerating ?? false
        let nativeScrollIsAnimating = isNativeScrollAnimating(scrollView)
        let shouldArmUserScrollMotion = navigationTouchIsActive
            || nativeScrollIsDragging
            || nativeScrollIsDecelerating
        let mustAwaitNativeIdle = shouldArmUserScrollMotion
            || nativeScrollIsAnimating
        ChatBottomTrace.log(
            "NAVIGATION_REQUEST action=\(action) waitForIdle=\(mustAwaitNativeIdle)"
                + " armUserMotion=\(shouldArmUserScrollMotion)"
                + " tracking=\(scrollView?.isTracking ?? false)"
                + " dragging=\(nativeScrollIsDragging)"
                + " decelerating=\(nativeScrollIsDecelerating)"
                + " animating=\(nativeScrollIsAnimating) "
                + " pan=\(String(describing: scrollView?.panGestureRecognizer.state)) "
                + " touches=\(scrollView?.panGestureRecognizer.numberOfTouches ?? 0) "
                + chatBottomTraceState
        )
        if mustAwaitNativeIdle {
            // Concrete touch ownership and UIKit deceleration belong to the old
            // user motion. Keep only the newest command and publish it after
            // those states remain idle across main-queue turns. Do not gate on
            // SwiftUI's generic phase: it can stay stale at `.animating` after
            // the concrete scroll view has already stopped.
            pendingNavigationPromotionTask?.cancel()
            pendingNavigationPromotionTask = nil
            pendingNavigationRequest = request
            // A concrete user gesture/deceleration owns the existing user-motion
            // lease. A programmatic animation alone must be stopped and awaited,
            // but must not make its idle callback look like the end of a user drag.
            isNativeVerticalScrollMotionArmed = shouldArmUserScrollMotion
            // An accepted command stays visible while the old motion settles;
            // do not let the 1.1-second idle timer discard it.
            updateNavigationVisibility(isScrolling: true)
            schedulePendingMessageNavigationPromotion()
            if !navigationTouchIsActive {
                // A tap during finger-free momentum should stop that momentum on
                // the first tap, but the jump itself is promoted asynchronously.
                interruptNativeScrollMotion()
            }
            return
        }

        cancelPendingMessageNavigation()
        // The idle callback caused by stopping old momentum belongs to the old
        // user motion, not to the new explicit command.
        isNativeVerticalScrollMotionArmed = false
        interruptNativeScrollMotion()
        navigationRequest = request
    }

    private func cancelPendingMessageNavigation() {
        pendingNavigationPromotionTask?.cancel()
        pendingNavigationPromotionTask = nil
        pendingNavigationRequest = nil
    }

    private func cancelMessageNavigationForUserInteraction(reason: String) {
        guard navigationRequest != nil || pendingNavigationRequest != nil
                || navigationScrollTask != nil else { return }
        ChatBottomTrace.log("NAVIGATION_INTERRUPTED reason=\(reason) " + chatBottomTraceState)
        navigationScrollTask?.cancel()
        navigationScrollTask = nil
        navigationRequest = nil
        cancelPendingMessageNavigation()
        navigationAnchorMessageID = nil
        // The cancelled task's defer no longer owns this request. Detach here
        // before stopping UIKit motion, so its idle callback cannot re-arm follow.
        lastKnownNearBottom = false
        lastMeasuredNearBottom = false
        lastMeasuredAtBottom = false
        isUserScrollActive = true
        autoFollowEngaged = false
        keyboardBottomFollowIntent = false
        isNativeVerticalScrollMotionArmed = false
        interruptNativeScrollMotion()
    }

    private func interruptEdgeNavigationForNativeTouch(
        _ anchorID: ConversationBottomAnchorID,
        sequence: Int
    ) -> Bool {
        guard anchorID.positionRequest == currentConversationPositionRequest,
              currentEdgeNavigationSequence == sequence else { return false }
        cancelMessageNavigationForUserInteraction(reason: "nativeTouch")
        return true
    }

    private func schedulePendingMessageNavigationPromotion() {
        guard let request = pendingNavigationRequest else { return }
        pendingNavigationPromotionTask?.cancel()
        pendingNavigationPromotionTask = Task { @MainActor in
            // Start watching at enqueue time, including the iOS 17 window where
            // UIKit is tracking but SwiftUI never recognizes a DragGesture. Poll
            // rapidly at first, then cheaply until the finger is actually released.
            var delay = 0
            var consecutiveConcreteIdlePasses = 0
            var didRequestMomentumStop = false
            var concreteMotionWaitStartedAt: TimeInterval?
            var shouldForcePromotion = false
            while true {
                if delay == 0 {
                    await awaitNextMainQueueTurn()
                } else {
                    try? await Task.sleep(for: .milliseconds(delay))
                }
                // A replacement watcher for the same request may cancel this one.
                // A canceled task must never clear the replacement's state.
                guard !Task.isCancelled else { return }
                guard pendingNavigationRequest == request,
                      navigationRequestSequence == request.sequence,
                      currentConversationPositionRequest == request.positionRequest,
                      !model.isDrawerPresented,
                      DrawerInlineActionTapGate.allowsAction else {
                    if pendingNavigationRequest == request {
                        pendingNavigationRequest = nil
                        pendingNavigationPromotionTask = nil
                    }
                    return
                }
                let scrollView = chatScrollViewBox.scrollView
                reconcileSwiftUIGestureWithNativeTouchStateIfNeeded(scrollView)
                let navigationTouchIsActive = navigationScrollHasActiveTouch(scrollView)
                if navigationTouchIsActive {
                    consecutiveConcreteIdlePasses = 0
                    concreteMotionWaitStartedAt = nil
                    shouldForcePromotion = false
                    // A fresh touch begins a new momentum generation. If that
                    // touch later releases into deceleration, it needs its own
                    // one-shot stop before the remembered command can run.
                    didRequestMomentumStop = false
                    delay = min(max(delay * 2, 8), 80)
                    continue
                }
                let now = ProcessInfo.processInfo.systemUptime
                if concreteMotionWaitStartedAt == nil {
                    concreteMotionWaitStartedAt = now
                }
                let nativeScrollIsDragging = scrollView?.isDragging ?? false
                let nativeScrollIsDecelerating = scrollView?.isDecelerating ?? false
                let nativeScrollIsAnimating = isNativeScrollAnimating(scrollView)
                if (nativeScrollIsDragging
                    || nativeScrollIsDecelerating
                    || nativeScrollIsAnimating),
                   !shouldForcePromotion {
                    consecutiveConcreteIdlePasses = 0
                    if !didRequestMomentumStop {
                        didRequestMomentumStop = true
                        ChatBottomTrace.log(
                            "NAVIGATION_PENDING_INTERRUPT action=\(request.action) "
                                + chatBottomTraceState
                        )
                        interruptNativeScrollMotion()
                    }
                    let waitDuration = now - (concreteMotionWaitStartedAt ?? now)
                    if waitDuration < 1.5 {
                        // Re-enter later so the UIKit stop and any resulting
                        // SwiftUI phase callback can settle first.
                        delay = min(max(delay * 2, 8), 80)
                        continue
                    }
                    // Concrete UIKit flags should clear after the public stop API.
                    // If a system transition leaves them stale, the explicit tap
                    // still wins after one bounded final stop instead of remaining
                    // queued forever.
                    shouldForcePromotion = true
                    ChatBottomTrace.log(
                        "NAVIGATION_PENDING_FORCE_PROMOTE action=\(request.action)"
                            + " dragging=\(nativeScrollIsDragging)"
                            + " decelerating=\(nativeScrollIsDecelerating)"
                            + " animating=\(nativeScrollIsAnimating) "
                            + chatBottomTraceState
                    )
                    interruptNativeScrollMotion()
                }

                // Two real main-queue turns with no concrete touch or motion close
                // the synchronous-stop race without a normal-path fixed delay. A
                // stale generic SwiftUI `.animating` phase cannot deadlock the
                // accepted navigation command.
                consecutiveConcreteIdlePasses += 1
                guard consecutiveConcreteIdlePasses >= 2 else {
                    delay = 0
                    continue
                }

                pendingNavigationRequest = nil
                pendingNavigationPromotionTask = nil
                isNativeVerticalScrollMotionArmed = false
                ChatBottomTrace.log(
                    "NAVIGATION_PENDING_PROMOTE action=\(request.action) "
                        + chatBottomTraceState
                )
                navigationRequest = request
                return
            }
        }
    }

    private func reconcileSwiftUIGestureWithNativeTouchStateIfNeeded(
        _ scrollView: UIScrollView?
    ) {
        guard let scrollView,
              isVerticalScrollGestureActive,
              !nativeScrollHasActiveTouch(scrollView) else { return }
        scrollDragIsVertical = nil
        isVerticalScrollGestureActive = false
        ChatBottomTrace.log(
            "SWIFTUI_DRAG_RECONCILE reason=nativeTouchEnded"
                + " tracking=\(scrollView.isTracking)"
                + " dragging=\(scrollView.isDragging)"
                + " decelerating=\(scrollView.isDecelerating)"
                + " pan=\(String(describing: scrollView.panGestureRecognizer.state))"
                + " touches=\(scrollView.panGestureRecognizer.numberOfTouches) "
                + chatBottomTraceState
        )
    }

    private func navigationScrollHasActiveTouch(_ scrollView: UIScrollView?) -> Bool {
        guard let scrollView else { return isVerticalScrollGestureActive }
        return nativeScrollHasActiveTouch(scrollView)
    }

    private func nativeScrollHasActiveTouch(_ scrollView: UIScrollView?) -> Bool {
        guard let scrollView else { return false }
        if scrollView.isTracking
            || scrollView.panGestureRecognizer.numberOfTouches > 0 {
            return true
        }
        switch scrollView.panGestureRecognizer.state {
        case .began, .changed:
            return true
        default:
            return false
        }
    }

    private func isNativeScrollAnimating(_ scrollView: UIScrollView?) -> Bool {
        guard let scrollView else { return false }
        if #available(iOS 17.4, *) {
            return scrollView.isScrollAnimating
        }
        return false
    }

    private func awaitNextMainQueueTurn() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            DispatchQueue.main.async {
                continuation.resume()
            }
        }
    }

    private func interruptNativeScrollMotion() {
        guard let scrollView = chatScrollViewBox.scrollView else {
            ChatBottomTrace.log(
                "NATIVE_SCROLL_INTERRUPT_DROP reason=noScrollView " + chatBottomTraceState
            )
            return
        }
        guard !nativeScrollHasActiveTouch(scrollView) else {
            ChatBottomTrace.log(
                "NATIVE_SCROLL_INTERRUPT_DROP reason=activeTouch"
                    + " tracking=\(scrollView.isTracking)"
                    + " dragging=\(scrollView.isDragging)"
                    + " decelerating=\(scrollView.isDecelerating)"
                    + " pan=\(String(describing: scrollView.panGestureRecognizer.state)) "
                    + " touches=\(scrollView.panGestureRecognizer.numberOfTouches) "
                    + chatBottomTraceState
            )
            return
        }
        ChatBottomTrace.log(
            "NATIVE_SCROLL_INTERRUPT"
                + " tracking=\(scrollView.isTracking)"
                + " dragging=\(scrollView.isDragging)"
                + " decelerating=\(scrollView.isDecelerating)"
                + " pan=\(String(describing: scrollView.panGestureRecognizer.state)) "
                + " touches=\(scrollView.panGestureRecognizer.numberOfTouches) "
                + chatBottomTraceState
        )
        if #available(iOS 17.4, *) {
            scrollView.stopScrollingAndZooming()
        } else if scrollView.isDecelerating {
            scrollView.setContentOffset(scrollView.contentOffset, animated: false)
        }
    }

    @ViewBuilder
    private var emptyConversationArtwork: some View {
        let artwork = EmptyConversationView()
            .transition(.opacity.combined(with: .scale(scale: 0.97)))
        if usesSystemChatNavigation {
            // The iPad toolbar and composer already bound this space. Keep the
            // artwork reachable without letting its height displace the composer.
            GeometryReader { viewport in
                ScrollView {
                    artwork.frame(minHeight: viewport.size.height)
                }
                .scrollBounceBehavior(.basedOnSize)
                .scrollDismissesKeyboard(.interactively)
            }
            .padding(.horizontal, 18)
        } else if usesOuterDisplaySidebarButton {
            // The Duo cover screen can have less space above the keyboard
            // than the empty artwork plus its header inset. Keep decoration
            // out of the ZStack's minimum size so the send bar stays anchored.
            Color.clear.overlay {
                ViewThatFits(in: .vertical) {
                    artwork.padding(.top, 108)
                    Color.clear
                }
            }
            .padding(.horizontal, 18)
        } else {
            artwork
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .padding(.horizontal, 18)
                .padding(.top, 108)
        }
    }

    private var measuredComposer: some View {
        ComposerGeometryInput(
            geometry: composerGeometry,
            onEditorFocus: { [weak source = composerKeyboardMotionSource] in source?.inputView = $0 },
            onInputHeightChange: { composerHeight += $0 },
            onShellHeightChange: {
                composerGeometry.inputEdit = nil
                composerHeight += $0
            },
            onMeasuredHeight: updateComposerHeight
        )
            // ComposerView supplies 12 pt. Match the split reading column:
            // 18 pt row insets plus the wide assistant row's 10 pt end gap.
            .padding(.leading, usesSystemChatNavigation ? 6 : 0)
            .padding(.trailing, usesSystemChatNavigation ? 16 : 0)
            .environment(\.composerHeightPresentation, nil)
            #if DEBUG
            .onGeometryChange(for: CGRect.self) { proxy in
                proxy.frame(in: .global)
            } action: { frame in
                if StreamOcclusionProbe.enabled {
                    StreamOcclusionProbe.composerFrame = frame
                }
            }
            #endif
    }

    private func updateComposerHeight(_ measurement: ComposerShellMeasurement, allowsMotion: Bool) {
        let height = measurement.height
        guard height > 0 else { return }
        let previous = composerGeometry.lastMeasurement
        // The glass host can publish strip visibility before its new size.
        // Keep the last measured strip state until this editor actually resizes.
        if previous?.identity != measurement.identity || abs((previous?.height ?? 0) - height) > 0.5 {
            composerGeometry.lastMeasurement = measurement
        }
        let previousHeight = composerHeight
        guard abs(previousHeight - height) > 0.5 else { return }
        if measurement.attachmentStripResized(from: previous) {
            // Reduce Motion skips the animation, but the new attachment
            // height still needs to keep a visible message tail in view.
            withTransaction(Transaction(composerTranscriptLift: allowsMotion)) {
                composerGeometry.inputEdit = ComposerInputHeightEdit(targetShellHeight: height)
                composerHeight = height
            }
        } else {
            composerHeight = height
        }
        ChatBottomTrace.log(
            "COMPOSER_HEIGHT old=\(String(format: "%.1f", previousHeight))"
                + " new=\(String(format: "%.1f", height)) "
                + chatBottomTraceState
        )
    }

    /// Native message/spacer frames are relative to this mounted collection.
    /// The outer SwiftUI surface also contains the header's safe-area bar;
    /// keep its height for page sizing, never for native-frame visibility.
    /// Read the existing registration without observing the per-pan geometry
    /// relay from ChatView.body, which would rebuild all hosted messages.
    private var nativeViewportHeight: CGFloat {
        guard let scrollView = chatScrollViewBox.scrollView,
              scrollView === nativeTranscriptDriver.scrollView,
              scrollView.window != nil,
              scrollView.bounds.height.isFinite,
              scrollView.bounds.height > 0 else { return 0 }
        return scrollView.bounds.height
    }

    private var composerBottomClearance: CGFloat {
        ComposerHeightPresentation.bottomClearance(
            for: composerHeight, additionalMessageClearance: composerMessageClearance
        )
    }

    // Preserve the accepted visual gap between the editor and message tail.
    // Cap unusually tall fonts; keep this out of the shell and controls' layout.
    private var composerMessageClearance: CGFloat { min(32, composerLineHeight) }

    private var composerLineHeight: CGFloat {
        ceil(AppFontStore.uiFont(
            postScriptName: model.preferences.appFontPostScriptName,
            size: 18 * CGFloat(model.preferences.chatFontScale)
        ).lineHeight)
    }

    private var composerOverlayBottomClearance: CGFloat {
        ComposerHeightPresentation.bottomClearance(for: composerHeight)
    }

    private var floatingHeaderClearance: CGFloat {
        8 + 50 + 14
    }

    private var topContentSpacerHeight: CGFloat {
        if usesSystemChatNavigation { return 0 }
        if #available(iOS 26.0, *) {
            let compactEffectHeight = min(topSafeAreaInset, ChatHeaderMetrics.maximumReservedHeight)
            return 8 + 50 + max(0, topSafeAreaInset - compactEffectHeight)
        }
        return floatingHeaderClearance
    }

    private var messageListTopPadding: CGFloat {
        22
    }

    private var conversationMessageSpacing: CGFloat {
        CGFloat(model.preferences.effectiveChatBubbleSpacing)
    }

    private func requestRegeneration(for message: ChatMessage) {
        cancelCodeDisclosure(reason: "regeneration")
        dismissKeyboard()
        model.performCardHaptic()
        guard !model.isConversationStreaming(message.conversationID) else { return }
        if model.preferences.showRegenerateConfirmDialog {
            regenerationConfirmationMessage = message
        } else {
            beginRegeneration(for: message)
        }
    }

    private func submitMessageEdit(_ draft: MessageEditDraft) {
        let original = draft.original
        guard original.conversationID == model.selectedConversationID else {
            model.endMessageEdit(draft)
            return
        }
        ChatBottomTrace.log("EDIT_SEND_STARTED")
        if original.isPendingUserSend == true {
            let saved = model.editMessage(original.id, text: draft.text, attachments: draft.attachments, sendAfterSave: true) != nil
            model.endMessageEdit(draft, saved: saved)
            return
        }
        cancelCodeDisclosure(reason: "editSend")
        messageViewportTransitionCoordinator.coverTranscript(nativeTranscriptDriver.generationTransitionView,
            compositedIn: nativeTranscriptDriver.generationTransitionSurface) { token in
            guard original.conversationID == model.selectedConversationID,
                  let editedID = model.editMessage(original.id, text: draft.text, attachments: draft.attachments,
                                                   keepUnchangedUserVersion: true) else {
                model.endMessageEdit(draft)
                messageViewportTransitionCoordinator.cancelAll(reason: "editNotApplied")
                return
            }
            model.endMessageEdit(draft, saved: true)
            beginMessageGenerationNavigation(messageID: editedID, conversationID: original.conversationID,
                                             editedRole: original.role, transitionToken: token)
        }
    }

    private func beginRegeneration(for message: ChatMessage) {
        messageViewportTransitionCoordinator.coverTranscript(nativeTranscriptDriver.generationTransitionView,
            compositedIn: nativeTranscriptDriver.generationTransitionSurface) { token in
            beginMessageGenerationNavigation(messageID: message.id, conversationID: message.conversationID,
                                             transitionToken: token)
        }
    }

    private func beginMessageGenerationNavigation(
        messageID: UUID, conversationID: UUID, editedRole: ChatMessage.Role? = nil,
        transitionToken: UUID?
    ) {
        guard conversationID == model.selectedConversationID else {
            messageViewportTransitionCoordinator.cancelAll(reason: "generationConversationChanged")
            return
        }
        let sendsEditedMessage = editedRole != nil
        let readsFromStart = model.preferences.readsRepliesFromStart && (editedRole == nil || editedRole == .user)
        // An edit lands on the selected version of that question, even inside a batch.
        let fromBatchStart = readsFromStart && !sendsEditedMessage
        guard let userMessageID = model.regenerationUserMessageID(around: messageID, fromBatchStart: fromBatchStart) else {
            messageViewportTransitionCoordinator.cancelAll(reason: "missingUserTarget")
            if sendsEditedMessage { model.sendEditedMessage(messageID) }
            return
        }
        guard model.selectConversation(conversationID, targeting: userMessageID,
                                       regenerationSourceMessageID: messageID,
                                       sendsEditedMessageAfterLanding: sendsEditedMessage,
                                       readsReplyFromStart: readsFromStart, closeDrawer: false),
              let targetRequest = model.pendingMessageTargetNavigationRequest else {
            messageViewportTransitionCoordinator.cancelAll(reason: "selectionRejected")
            return
        }
        if let transitionToken { messageViewportTransitionCoordinator.bind(transitionToken, to: targetRequest.id) }
    }

    private var isPositioningCurrentConversation: Bool {
        guard positioningConversationID == model.selectedConversationID
                || model.conversationBottomReturnTargetID == model.selectedConversationID
        else { return false }
        return !model.messages.isEmpty
    }

    private var isOrdinaryConversationReturn: Bool {
        guard positioningConversationID == model.selectedConversationID
                || model.conversationBottomReturnTargetID == model.selectedConversationID
        else { return false }
        return !model.selectedConversationIsStreaming
            && !model.isComposerFocused
            && !isComposerKeyboardPresented
            && pendingKeyboardViewportPin == nil
            && !hasActiveKeyboardDismissalWork
            && !isVersionReplacementInProgress
    }

    private var isFreshConversationFirstMessage: Bool {
        newConversationFirstMessageID == model.selectedConversationID
    }

    private func isFreshConversationInitialSend(
        _ request: UserMessageSendPositionRequest
    ) -> Bool {
        guard isFreshConversationFirstMessage else { return false }
        return model.messages.first(where: { $0.role == .user })?.id == request.messageID
    }

    private var isFreshConversationFollowSuppressed: Bool {
        newConversationFollowSuppressionID == model.selectedConversationID
    }

    private var isUserMessageSendPositioning: Bool {
        activeUserMessageSendPositionRequestID != nil
            || model.pendingUserMessageSendPositionRequest?.conversationID == model.selectedConversationID
    }

    private var selectedMessageTargetNavigationRequest:
        MessageTargetNavigationRequest? {
        guard let request = model.pendingMessageTargetNavigationRequest,
              request.conversationID == model.selectedConversationID,
              request.conversationPositionRequest
                == model.conversationBottomReturnRequest else {
            return nil
        }
        return request
    }

    private var isMessageTargetNavigationActive: Bool {
        if selectedMessageTargetNavigationRequest != nil {
            return true
        }
        if let pendingNavigationRequest,
           case .message = pendingNavigationRequest.action {
            return true
        }
        if let navigationRequest,
           case .message = navigationRequest.action {
            return true
        }
        return false
    }

    private var isMessageTargetNavigationOwned: Bool {
        isMessageTargetNavigationActive || landedMessageTargetRequest != nil
    }

    private func finishRegenerationTargetNavigationIfNeeded() {
        guard let request = landedMessageTargetRequest,
              request.regenerationSourceMessageID != nil,
              request.conversationID == model.selectedConversationID,
              request.conversationPositionRequest
                == model.conversationBottomReturnRequest,
              !model.hasLaterMessages,
              let tail = model.messages.last,
              tail.isStreaming,
              tail.id == model.activeStreamingMessageID(for: request.conversationID)
        else { return }
        // Regeneration first lands on its user row. Once its new reply is the
        // actual conversation tail, that completed target must yield to the
        // existing streaming follower. A user drag already clears this request;
        // a historical regeneration cannot pin an unrelated later reply.
        landedMessageTargetRequest = nil
        navigationAnchorMessageID = nil
        autoFollowEngaged = allowsConversationAutoFollow
        ChatBottomTrace.log(
            "REGENERATION_TARGET_RELEASED"
                + " request=\(ChatBottomTrace.shortID(request.id))"
                + " tail=\(ChatBottomTrace.shortID(tail.id)) "
                + chatBottomTraceState
        )
    }

    private var ownsCurrentDoubleEdgeNavigation: Bool {
        let positionRequest = currentConversationPositionRequest
        func owns(_ request: MessageNavigationRequest?) -> Bool {
            guard let request,
                  request.positionRequest == positionRequest else { return false }
            return request.action == .top || request.action == .bottom
        }
        return owns(navigationRequest) || owns(pendingNavigationRequest)
    }

    private var currentEdgeNavigationNativeReleaseID:
        EdgeNavigationNativeReleaseID? {
        guard navigationScrollTask == nil,
              let request = navigationRequest,
              request.positionRequest == currentConversationPositionRequest,
              request.action == .top || request.action == .bottom else {
            return nil
        }
        return EdgeNavigationNativeReleaseID(
            sequence: request.sequence,
            positionRequest: request.positionRequest,
            sourceAnchorID: currentConversationBottomAnchorID
        )
    }

    private var currentEdgeNavigationSequence: Int? {
        guard let request = navigationRequest,
              request.positionRequest == currentConversationPositionRequest,
              request.action == .top || request.action == .bottom else { return nil }
        return request.sequence
    }

    private var hasCurrentConcreteLatestBottomContent: Bool {
        hasCurrentConcreteLatestBottomContent(measuredReadingTailID: nil)
    }

    private func hasCurrentConcreteLatestBottomContent(measuredReadingTailID: UUID?) -> Bool {
        let anchorID = currentConversationBottomAnchorID
        guard !model.hasLaterMessages, nativeConversationContentReadyAnchorID == anchorID else { return false }
        // Completing a reply can temporarily remove its reported frame.
        // The native gesture already measured this same row at the live bottom.
        if let measuredReadingTailID, measuredReadingTailID == anchorID.messageIDs.last { return true }
        return hasConcreteTailFrame(for: anchorID)
    }

    private var hasConcreteNativeUserScrollOwnership: Bool {
        guard let scrollView = chatScrollViewBox.scrollView,
              scrollView.window != nil else { return false }
        return nativeScrollHasActiveTouch(scrollView)
            || scrollView.isTracking
            || scrollView.isDragging
            || scrollView.isDecelerating
    }

    private var readingLayoutMessageID: UUID? {
        if let id = model.heldReadingTurn?.firstMessageID { return id }
        guard model.preferences.readsRepliesFromStart,
              let request = selectedMessageTargetNavigationRequest, request.readsReplyFromStart else { return nil }
        return request.messageID
    }

    private var allowsConversationAutoFollow: Bool {
        model.heldReadingTurn == nil && model.preferences.autoScrollEnabled
    }

    private func resumeFollowingReadingTurn(_ end: NativeChatReadingEnd) {
        guard model.readingTurn?.firstMessageID == end.turnID, !model.hasLaterMessages,
              model.preferences.autoScrollEnabled, !hasConcreteNativeUserScrollOwnership else { return }
        let openingKeyboard = end.keyboardOpened && (isComposerKeyboardPresented || model.isComposerFocused)
        guard !end.requiresKeyboard || openingKeyboard else { return }
        model.followReadingTurn(end.turnID)
        // The finger reached the old edge before the keyboard resized it.
        // Resume the keyboard's motion from the displayed offset at finger-up.
        if openingKeyboard, applyKeyboardViewportPin(measuredReadingTailID: end.tailID) { return }
        userScrollIdleTask?.cancel()
        isUserScrollActive = false
        autoFollowEngaged = true
        if currentUIKitBottomState?.isAtBottom == true {
            nativeTranscriptDriver.armBottomPin()
        } else {
            // New lines can move the edge again during catch-up. Reuse the
            // send trajectory so each frame follows the measured destination.
            nativeTranscriptDriver.animateReadingTurn(to: .bottom, duration: 0.22, timing: .send)
        }
    }

    private var shouldKeepNativeBottomPosition: Bool {
        guard model.heldReadingTurn == nil, messageReplacementRequest == nil else { return false }
        // Row identities share the same send-presentation admission as
        // `messages`; their cached array avoids copying every visible message.
        guard !model.transcriptMessageIDs.isEmpty else { return false }
        // A tap that dismisses the keyboard briefly tracks the scroll view,
        // but does not transfer its existing keyboard motion to a user drag.
        let isKeyboardFollowTouch = keyboardBottomFollowIntent
            && !isVerticalScrollGestureActive
            && !isNativeVerticalScrollMotionArmed
            && chatScrollViewBox.scrollView.map {
                !$0.isDragging && !$0.isDecelerating
            } == true
        guard !hasConcreteNativeUserScrollOwnership || isKeyboardFollowTouch else {
            return false
        }
        // A historical window's local bottom is not the semantic end of the
        // conversation. Never let it re-arm a retained native `.bottom` edge.
        guard !model.hasLaterMessages else { return false }
        // A newly created conversation intentionally grows from the header.
        // Once it is left and opened again it follows the normal bottom rule.
        if isFreshConversationFollowSuppressed {
            return false
        }
        // Sending owns a concrete-row handoff. Native edge pinning is withheld
        // until that real row and the current concrete tail both acknowledge;
        // a spacer coordinate alone cannot acknowledge a real message row.
        if isUserMessageSendPositioning {
            return false
        }
        // A favorite owns a concrete message row. Keep the native semantic
        // bottom position from re-engaging while that exact target is
        // materialized, animated, and corrected from measured geometry.
        if isMessageTargetNavigationOwned {
            return false
        }
        if ownsCurrentDoubleEdgeNavigation {
            return false
        }
        if isPositioningCurrentConversation {
            return true
        }
        return allowsConversationAutoFollow
            && autoFollowEngaged
            && !isUserScrollActive
    }

    private var shouldPauseStreamingFollowOnNativeTouch: Bool {
        // A body tap that dismisses the composer belongs to the keyboard
        // handoff. Do not turn its touch-down into a reading-position pause;
        // real pans still acquire ownership through the drag paths below.
        model.selectedConversationIsStreaming
            && allowsConversationAutoFollow
            && autoFollowEngaged
            && !isUserScrollActive
            && !model.isComposerFocused
            && !isComposerKeyboardPresented
            && !nativeTranscriptDriver.externalViewportMotion
            && !isFreshConversationFollowSuppressed
            && !isUserMessageSendPositioning
            && !isMessageTargetNavigationOwned
            && !ownsCurrentDoubleEdgeNavigation
            && !isPositioningCurrentConversation
            && automaticReasoningCollapseOwner == nil
            && !model.hasLaterMessages
    }

    private func updateManualStreamingReasoningCollapse(
        messageID: UUID,
        segmentID: UUID,
        isCollapsed: Bool
    ) {
        let anchorID = currentConversationBottomAnchorID
        let key = ManualStreamingReasoningCollapseKey(
            anchorID: anchorID,
            tailMessageID: messageID,
            segmentID: segmentID
        )
        guard anchorID.messageIDs.last == messageID,
              model.messages.last?.reasoningSegments.last?.id == segmentID else {
            if !isCollapsed,
               manualStreamingReasoningCollapseSuppression == key {
                manualStreamingReasoningCollapseSuppression = nil
            }
            return
        }

        if isCollapsed {
            manualStreamingReasoningCollapseSuppression = key
            clearAutomaticReasoningCollapseAuthorization(
                reason: "manualStreamingCollapse"
            )
            if automaticReasoningCollapseOwner?.identity.tailMessageID
                    == messageID,
               automaticReasoningCollapseOwner?.identity.segmentID
                    == segmentID {
                cancelAutomaticReasoningCollapseOwner(
                    reason: "manualStreamingCollapse"
                )
            }
        } else if manualStreamingReasoningCollapseSuppression == key {
            manualStreamingReasoningCollapseSuppression = nil
        }
        ChatBottomTrace.log(
            "REASONING_MANUAL_STREAMING_COLLAPSE"
                + " tail=\(ChatBottomTrace.shortID(messageID))"
                + " segment=\(ChatBottomTrace.shortID(segmentID))"
                + " collapsed=\(isCollapsed) "
                + chatBottomTraceState
        )
    }

    private func updateAutomaticReasoningCollapseAuthorization(
        from previous: AutomaticReasoningCollapseObservation?,
        to current: AutomaticReasoningCollapseObservation?
    ) {
        if let suppressed = manualStreamingReasoningCollapseSuppression,
           let current,
           current.anchorID != suppressed.anchorID
            || current.tailMessageID != suppressed.tailMessageID
            || current.segmentID != suppressed.segmentID {
            manualStreamingReasoningCollapseSuppression = nil
        }

        if let owner = automaticReasoningCollapseOwner {
            let stillMatchesOwner = current.map {
                $0.anchorID == owner.identity.anchorID
                    && $0.tailMessageID == owner.identity.tailMessageID
                    && $0.segmentID == owner.identity.segmentID
                    && $0.finishedAt == owner.identity.finishedAt
                    && $0.autoCollapseEnabled
                    && !$0.isExpanded
                    && $0.hasVisibleText
            } ?? false
            if !stillMatchesOwner {
                cancelAutomaticReasoningCollapseOwner(
                    reason: "collapseIdentityChanged"
                )
            }
        }

        let isStableAutomaticFinishTransition: Bool
        if let previous, let current {
            isStableAutomaticFinishTransition =
                previous.anchorID == current.anchorID
                && previous.tailMessageID == current.tailMessageID
                && previous.segmentID == current.segmentID
                && previous.finishedAt == nil
                && current.finishedAt != nil
                && previous.isStreaming
                && previous.autoCollapseEnabled
                && current.autoCollapseEnabled
                && previous.isExpanded
                && !previous.hasVisibleText
                && !current.isExpanded
                && current.hasVisibleText
        } else {
            isStableAutomaticFinishTransition = false
        }

        if automaticReasoningCollapseOwner == nil,
           let checkpoint = automaticReasoningExpandedCheckpoint,
           let authorization = makeAutomaticReasoningCollapseAuthorization(
                for: current,
                checkpoint: checkpoint
           ) {
            let source = isStableAutomaticFinishTransition
                ? "stableTransition"
                : "checkpointRecovery"
            if automaticReasoningCollapseAuthorization != authorization {
                installAutomaticReasoningCollapseAuthorization(
                    authorization,
                    source: source,
                    currentStreaming: current?.isStreaming ?? false
                )
            }
            return
        }

        if isStableAutomaticFinishTransition {
            clearAutomaticReasoningCollapseAuthorization(
                reason: "checkpointUnavailable"
            )
            ChatBottomTrace.log(
                "REASONING_COLLAPSE_AUTHORIZE_REJECT reason=checkpointUnavailable "
                    + chatBottomTraceState
            )
            return
        }

        if let authorization = automaticReasoningCollapseAuthorization {
            let stillMatchesAuthorization =
                makeAutomaticReasoningCollapseAuthorization(
                    for: current,
                    checkpoint: authorization.checkpoint
                ) == authorization
            if !stillMatchesAuthorization {
                clearAutomaticReasoningCollapseAuthorization(
                    reason: "collapseIdentityChanged"
                )
            }
        } else if automaticReasoningCollapseOwner == nil,
                  let checkpoint = automaticReasoningExpandedCheckpoint {
            let stillMatchesExpandedCheckpoint = current.map {
                $0.anchorID == checkpoint.anchorID
                    && $0.tailMessageID == checkpoint.tailMessageID
                    && $0.segmentID == checkpoint.segmentID
                    && $0.finishedAt == nil
                    && $0.isStreaming
                    && $0.autoCollapseEnabled
                    && $0.isExpanded
                    && !$0.hasVisibleText
            } ?? false
            if !stillMatchesExpandedCheckpoint {
                automaticReasoningExpandedCheckpoint = nil
            }
        }
    }

    private func makeAutomaticReasoningCollapseAuthorization(
        for observation: AutomaticReasoningCollapseObservation?,
        checkpoint: AutomaticReasoningExpandedCheckpoint
    ) -> AutomaticReasoningCollapseAuthorization? {
        guard let observation,
              checkpoint.anchorID == observation.anchorID,
              checkpoint.tailMessageID == observation.tailMessageID,
              checkpoint.segmentID == observation.segmentID,
              let finishedAt = observation.finishedAt,
              observation.autoCollapseEnabled,
              !observation.isExpanded,
              observation.hasVisibleText,
              manualStreamingReasoningCollapseSuppression
                != ManualStreamingReasoningCollapseKey(
                    anchorID: observation.anchorID,
                    tailMessageID: observation.tailMessageID,
                    segmentID: observation.segmentID
                ) else {
            return nil
        }
        return AutomaticReasoningCollapseAuthorization(
            identity: AutomaticReasoningCollapseIdentity(
                anchorID: observation.anchorID,
                tailMessageID: observation.tailMessageID,
                segmentID: observation.segmentID,
                finishedAt: finishedAt
            ),
            checkpoint: checkpoint
        )
    }

    private func installAutomaticReasoningCollapseAuthorization(
        _ authorization: AutomaticReasoningCollapseAuthorization,
        source: String,
        currentStreaming: Bool
    ) {
        automaticReasoningCollapseAuthorizationWatchdogTask?.cancel()
        automaticReasoningCollapseAuthorizationGeneration &+= 1
        let generation = automaticReasoningCollapseAuthorizationGeneration
        automaticReasoningCollapseAuthorization = authorization
        automaticReasoningCollapseAuthorizationSampleCount = 0
        automaticReasoningCollapseAuthorizationDeadline =
            Date().addingTimeInterval(0.7)
        ChatBottomTrace.log(
            "REASONING_COLLAPSE_AUTHORIZE"
                + " source=\(source)"
                + " authorizationGeneration=\(generation)"
                + " tail=\(ChatBottomTrace.shortID(authorization.identity.tailMessageID))"
                + " segment=\(ChatBottomTrace.shortID(authorization.identity.segmentID))"
                + " currentStreaming=\(currentStreaming)"
                + " checkpointGeneration=\(authorization.checkpoint.frameGeneration)"
                + " checkpointHeight=\(String(format: "%.1f", authorization.checkpoint.frame.height)) "
                + chatBottomTraceState
        )
        automaticReasoningCollapseAuthorizationWatchdogTask = Task { @MainActor in
            do {
                try await Task.sleep(for: .milliseconds(700))
            } catch {
                return
            }
            guard generation == automaticReasoningCollapseAuthorizationGeneration,
                  automaticReasoningCollapseAuthorization == authorization,
                  automaticReasoningCollapseOwner == nil else { return }
            let remainsAtExactBottom = currentUIKitBottomState?.isAtBottom == true
            clearAutomaticReasoningCollapseAuthorization(
                reason: remainsAtExactBottom
                    ? "pendingExpiredAlreadyAtBottom"
                    : "pendingExpiredFailClosed"
            )
            if !remainsAtExactBottom {
                autoFollowEngaged = false
            }
            ChatBottomTrace.log(
                "REASONING_COLLAPSE_PENDING_EXPIRE"
                    + " authorizationGeneration=\(generation)"
                    + " exactBottom=\(remainsAtExactBottom)"
                    + " autoFollow=\(autoFollowEngaged) "
                    + chatBottomTraceState
            )
        }
    }

    private func currentAutomaticReasoningCollapseObservation(
        for anchorID: ConversationBottomAnchorID
    ) -> AutomaticReasoningCollapseObservation? {
        guard currentConversationBottomAnchorID == anchorID,
              let tailMessageID = anchorID.messageIDs.last,
              let tailMessage = model.messages.last,
              tailMessage.id == tailMessageID,
              tailMessage.role == .assistant,
              let lastSegment = tailMessage.reasoningSegments.last else {
            return nil
        }
        let autoCollapseEnabled = model.preferences.autoCollapseThinking
        let isThinking = lastSegment.finishedAt == nil
            && tailMessage.isStreaming
        let isExpanded = !model.preferences.fullyCollapseThinking
            && (isThinking
                || (!autoCollapseEnabled && lastSegment.finishedAt != nil)
                || lastSegment.expanded)
        return AutomaticReasoningCollapseObservation(
            anchorID: anchorID,
            tailMessageID: tailMessage.id,
            segmentID: lastSegment.id,
            finishedAt: lastSegment.finishedAt,
            messageUpdatedAt: tailMessage.updatedAt,
            isStreaming: tailMessage.isStreaming,
            autoCollapseEnabled: autoCollapseEnabled,
            isExpanded: isExpanded,
            hasVisibleText: !tailMessage.text.isEmpty
        )
    }

    private func reduceAutomaticReasoningCollapseGeometry(
        _ change: AutomaticReasoningCollapseGeometryChange,
        claimSemanticOwner: (AutomaticReasoningCollapseOwnerID) -> Void
    ) -> AutomaticReasoningCollapseGeometryDisposition {
        if let owner = automaticReasoningCollapseOwner,
           owner.id.anchorID == change.anchorID {
            return .owned(owner.id)
        }

        let authorization: AutomaticReasoningCollapseAuthorization
        let authorizationSource: String
        if let queuedAuthorization = automaticReasoningCollapseAuthorization {
            authorization = queuedAuthorization
            authorizationSource = "observation"
        } else if let checkpoint = automaticReasoningExpandedCheckpoint,
                  let currentObservation =
                    currentAutomaticReasoningCollapseObservation(
                        for: change.anchorID
                    ),
                  let recoveredAuthorization =
                    makeAutomaticReasoningCollapseAuthorization(
                        for: currentObservation,
                        checkpoint: checkpoint
                    ) {
            authorization = recoveredAuthorization
            authorizationSource = "geometryRecovery"
            installAutomaticReasoningCollapseAuthorization(
                recoveredAuthorization,
                source: authorizationSource,
                currentStreaming: currentObservation.isStreaming
            )
            ChatBottomTrace.log(
                "REASONING_COLLAPSE_AUTHORIZE_RECOVERED"
                    + " source=geometry"
                    + " tail=\(ChatBottomTrace.shortID(recoveredAuthorization.identity.tailMessageID))"
                    + " segment=\(ChatBottomTrace.shortID(recoveredAuthorization.identity.segmentID))"
                    + " currentStreaming=\(currentObservation.isStreaming) "
                    + chatBottomTraceState
            )
        } else {
            return .unowned
        }

        let identity = authorization.identity
        let checkpoint = authorization.checkpoint
        let contentHeightDelta = change.contentHeight
            - change.previousContentHeight
        let cumulativeContentHeightDelta = change.contentHeight
            - checkpoint.contentHeight

        guard identity.anchorID == change.anchorID,
              checkpoint.anchorID == change.anchorID,
              checkpoint.tailMessageID == identity.tailMessageID,
              checkpoint.segmentID == identity.segmentID,
              manualStreamingReasoningCollapseSuppression
                != ManualStreamingReasoningCollapseKey(
                    anchorID: identity.anchorID,
                    tailMessageID: identity.tailMessageID,
                    segmentID: identity.segmentID
              ),
              currentConversationBottomAnchorID == change.anchorID,
              allowsConversationAutoFollow,
              model.preferences.autoCollapseThinking,
              !model.hasLaterMessages,
              let tailMessageID = change.anchorID.messageIDs.last,
              identity.tailMessageID == tailMessageID,
              let tailMessage = model.messages.last,
              tailMessage.id == tailMessageID,
              tailMessage.role == .assistant,
              !tailMessage.text.isEmpty,
              let lastSegment = tailMessage.reasoningSegments.last,
              lastSegment.id == identity.segmentID,
              lastSegment.finishedAt == identity.finishedAt,
              !lastSegment.expanded else {
            return consumeAutomaticReasoningCollapseAuthorization(
                reason: "identity",
                source: authorizationSource,
                contentHeightDelta: contentHeightDelta,
                cumulativeContentHeightDelta: cumulativeContentHeightDelta
            )
        }

        guard shouldKeepNativeBottomPosition,
              autoFollowEngaged,
              !change.positionWasUserOwned,
              !isUserScrollActive,
              !isVerticalScrollGestureActive,
              !isNativeVerticalScrollMotionArmed,
              let scrollView = chatScrollViewBox.scrollView,
              !nativeScrollHasActiveTouch(scrollView),
              !scrollView.isTracking,
              !scrollView.isDragging,
              !scrollView.isDecelerating else {
            return consumeAutomaticReasoningCollapseAuthorization(
                reason: "userOwnership",
                source: authorizationSource,
                contentHeightDelta: contentHeightDelta,
                cumulativeContentHeightDelta: cumulativeContentHeightDelta
            )
        }

        guard !isFreshConversationFollowSuppressed,
              !model.isCompressingContext,
              !model.isDrawerPresented,
              !isConversationDrawerClosePending(
                change.anchorID.positionRequest.conversationID
              ),
              !isPositioningCurrentConversation,
              conversationReturnTask == nil,
              !isUserMessageSendPositioning,
              !isVersionReplacementInProgress,
              navigationRequest == nil,
              pendingNavigationRequest == nil,
              navigationScrollTask == nil,
              messageTargetNavigationTask == nil,
              !isMessageTargetNavigationOwned,
              pendingKeyboardViewportPin == nil,
              keyboardViewportPinTask == nil,
              keyboardNativeSettleTask == nil,
              pendingKeyboardDismissalDeadline == nil,
              !isKeyboardDismissalTransition,
              !isKeyboardDismissalGeometryRecoveryActive,
              keyboardDismissalViewportPinRequest == nil,
              !isCodeDisclosureInProgress else {
            return consumeAutomaticReasoningCollapseAuthorization(
                reason: "competingOwner",
                source: authorizationSource,
                contentHeightDelta: contentHeightDelta,
                cumulativeContentHeightDelta: cumulativeContentHeightDelta
            )
        }

        guard change.previousContentHeight.isFinite,
              change.contentHeight.isFinite,
              change.previousContainerHeight.isFinite,
              change.containerHeight.isFinite,
              change.signedDistanceFromBottom.isFinite,
              abs(change.previousContainerHeight - change.containerHeight) <= 1,
              checkpoint.frame.minX.isFinite,
              checkpoint.frame.minY.isFinite,
              checkpoint.frame.width.isFinite,
              checkpoint.frame.height.isFinite,
              checkpoint.contentHeight.isFinite,
              checkpoint.contentOffsetY.isFinite,
              checkpoint.minimumOffsetY.isFinite,
              checkpoint.adjustedContentInsetBottom.isFinite,
              nativeViewportHeight > 0,
              checkpoint.frame.maxY > 0,
              checkpoint.frame.minY < nativeViewportHeight,
              ObjectIdentifier(scrollView) == checkpoint.scrollViewIdentity,
              scrollView.window != nil,
              scrollView.bounds.height > 0,
              scrollView.contentSize.height.isFinite,
              scrollView.contentOffset.x.isFinite,
              scrollView.contentOffset.y.isFinite,
              abs(
                -scrollView.adjustedContentInset.top
                    - checkpoint.minimumOffsetY
              ) <= 1,
              abs(
                scrollView.adjustedContentInset.bottom
                    - checkpoint.adjustedContentInsetBottom
              ) <= 1 else {
            return consumeAutomaticReasoningCollapseAuthorization(
                reason: "containerGeometry",
                source: authorizationSource,
                contentHeightDelta: contentHeightDelta,
                cumulativeContentHeightDelta: cumulativeContentHeightDelta
            )
        }

        let predictedTailHeight = checkpoint.frame.height
            + cumulativeContentHeightDelta
        let predictedTailMaxY = checkpoint.frame.maxY
            + cumulativeContentHeightDelta
        let currentOffset = scrollView.contentOffset
        let minimumOffsetY = -scrollView.adjustedContentInset.top
        let targetOffsetY = max(
            minimumOffsetY,
            change.contentHeight - scrollView.bounds.height
                + scrollView.adjustedContentInset.bottom
        )
        let expandedBottomOffsetY = max(
            minimumOffsetY,
            checkpoint.contentHeight - scrollView.bounds.height
                + checkpoint.adjustedContentInsetBottom
        )
        let reconstructedTargetOffsetY = currentOffset.y
            + change.signedDistanceFromBottom
        let currentContentHeight = scrollView.contentSize.height
        let expectedContentHeightLowerBound = min(
            change.contentHeight,
            checkpoint.contentHeight
        ) - 8
        let expectedContentHeightUpperBound = max(
            change.contentHeight,
            checkpoint.contentHeight
        ) + 8

        if currentUIKitBottomState?.isAtBottom == true,
           abs(change.signedDistanceFromBottom) <= 2 {
            clearAutomaticReasoningCollapseAuthorization(
                reason: "collapseSettledAtExactBottom"
            )
            ChatBottomTrace.log(
                "REASONING_COLLAPSE_GEOMETRY disposition=consumedUnowned"
                    + " reason=alreadyAtBottom"
                    + " source=\(authorizationSource) "
                    + chatBottomTraceState
            )
            return .consumedUnowned
        }

        let hasDecisiveCumulativeShrink =
            cumulativeContentHeightDelta < -2
            && change.signedDistanceFromBottom < -2
            && abs(
                cumulativeContentHeightDelta
                    - change.signedDistanceFromBottom
            ) <= 12
        let hasStableCollapsedTarget = predictedTailHeight > 2
            && predictedTailHeight < checkpoint.frame.height - 2
            && predictedTailMaxY <= 0
            && targetOffsetY.isFinite
            && expandedBottomOffsetY.isFinite
            && reconstructedTargetOffsetY.isFinite
            && abs(
                checkpoint.contentOffsetY - expandedBottomOffsetY
            ) <= 3
            && currentContentHeight >= expectedContentHeightLowerBound
            && currentContentHeight <= expectedContentHeightUpperBound
            && currentOffset.y >= targetOffsetY - 2
            && currentOffset.y <= checkpoint.contentOffsetY + 4
            && abs(reconstructedTargetOffsetY - targetOffsetY) <= 8
            && targetOffsetY >= minimumOffsetY
            && targetOffsetY < currentOffset.y - 2

        guard hasDecisiveCumulativeShrink,
              hasStableCollapsedTarget else {
            return retainAutomaticReasoningCollapseAuthorizationForNextSample(
                reason: hasDecisiveCumulativeShrink
                    ? "targetReconstruction"
                    : "collapseDelta",
                source: authorizationSource,
                contentHeightDelta: contentHeightDelta,
                cumulativeContentHeightDelta: cumulativeContentHeightDelta,
                signedDistanceFromBottom: change.signedDistanceFromBottom,
                predictedTailHeight: predictedTailHeight,
                predictedTailMaxY: predictedTailMaxY
            )
        }

        clearAutomaticReasoningCollapseAuthorization(reason: "ownerAdmitted")

        // These tasks are programmatic writers for the same bottom intent.
        // Cancel them only after every user-motion and geometry proof above
        // has passed, immediately before this owner performs its single write.
        let cancelledStreamFollow = streamingTailRecoveryTask != nil
        streamingTailRecoveryTask?.cancel()
        streamingTailRecoveryTask = nil
        automaticReasoningCollapseOwnerGeneration &+= 1
        let ownerID = AutomaticReasoningCollapseOwnerID(
            anchorID: change.anchorID,
            generation: automaticReasoningCollapseOwnerGeneration
        )
        // Every guard and target calculation is complete. Only a definitely
        // consumed decision may release the modifier's persistent edge, and it
        // must do so synchronously before root installs/writes this owner.
        claimSemanticOwner(ownerID)
        automaticReasoningCollapseRearmRequest = nil
        automaticReasoningCollapseOwner = AutomaticReasoningCollapseOwner(
            id: ownerID,
            identity: identity,
            checkpoint: checkpoint,
            appliedOffsetY: targetOffsetY,
            didRequestBottomRearm: false,
            didAcknowledgeBottomRearm: false,
            bottomRearmAttempt: 0
        )
        automaticReasoningCollapseOwnerLifecycle &+= 1
        scheduleAutomaticReasoningCollapseOwnerWatchdog(ownerID: ownerID)

        // Install both local and root ownership before stopping the old native
        // animation. Any synchronous phase/geometry callback caused by the
        // interruption therefore sees the collapse fence.
        if isNativeScrollAnimating(scrollView) {
            interruptNativeScrollMotion()
        }

        let writeOffset = scrollView.contentOffset
        ChatBottomTrace.log(
            "REASONING_COLLAPSE_OWNER_ADMIT"
                + " source=\(authorizationSource)"
                + " generation=\(ownerID.generation)"
                + " tail=\(ChatBottomTrace.shortID(tailMessageID))"
                + " oldContentH=\(String(format: "%.1f", change.previousContentHeight))"
                + " contentH=\(String(format: "%.1f", change.contentHeight))"
                + " delta=\(String(format: "%.1f", change.signedDistanceFromBottom))"
                + " fromY=\(String(format: "%.1f", writeOffset.y))"
                + " targetY=\(String(format: "%.1f", targetOffsetY))"
                + " cancelStream=\(cancelledStreamFollow)"
                + chatBottomTraceState
        )
        UIView.performWithoutAnimation {
            scrollView.setContentOffset(
                CGPoint(x: writeOffset.x, y: targetOffsetY),
                animated: false
            )
        }
        return .owned(ownerID)
    }

    private func retainAutomaticReasoningCollapseAuthorizationForNextSample(
        reason: String,
        source: String,
        contentHeightDelta: CGFloat,
        cumulativeContentHeightDelta: CGFloat,
        signedDistanceFromBottom: CGFloat,
        predictedTailHeight: CGFloat,
        predictedTailMaxY: CGFloat
    ) -> AutomaticReasoningCollapseGeometryDisposition {
        automaticReasoningCollapseAuthorizationSampleCount += 1
        let sampleCount = automaticReasoningCollapseAuthorizationSampleCount
        let deadlineExpired = automaticReasoningCollapseAuthorizationDeadline
            .map { Date() >= $0 } ?? true
        guard sampleCount < 12, !deadlineExpired else {
            let remainsAtExactBottom = currentUIKitBottomState?.isAtBottom == true
            clearAutomaticReasoningCollapseAuthorization(
                reason: remainsAtExactBottom
                    ? "pendingBoundAlreadyAtBottom"
                    : "pendingBoundFailClosed"
            )
            if !remainsAtExactBottom {
                autoFollowEngaged = false
            }
            ChatBottomTrace.log(
                "REASONING_COLLAPSE_GEOMETRY disposition=consumedUnowned"
                    + " reason=pendingBound"
                    + " sample=\(sampleCount)"
                    + " exactBottom=\(remainsAtExactBottom)"
                    + " autoFollow=\(autoFollowEngaged) "
                    + chatBottomTraceState
            )
            return .consumedUnowned
        }
        ChatBottomTrace.log(
            "REASONING_COLLAPSE_GEOMETRY disposition=pendingCollapseSample"
                + " reason=\(reason)"
                + " source=\(source)"
                + " sample=\(sampleCount)"
                + " stepDelta=\(String(format: "%.1f", contentHeightDelta))"
                + " cumulativeDelta=\(String(format: "%.1f", cumulativeContentHeightDelta))"
                + " distance=\(String(format: "%.1f", signedDistanceFromBottom))"
                + " predictedHeight=\(String(format: "%.1f", predictedTailHeight))"
                + " predictedMaxY=\(String(format: "%.1f", predictedTailMaxY)) "
                + chatBottomTraceState
        )
        return .pendingCollapseSample
    }

    private func consumeAutomaticReasoningCollapseAuthorization(
        reason: String,
        source: String,
        contentHeightDelta: CGFloat,
        cumulativeContentHeightDelta: CGFloat
    ) -> AutomaticReasoningCollapseGeometryDisposition {
        clearAutomaticReasoningCollapseAuthorization(reason: reason)
        ChatBottomTrace.log(
            "REASONING_COLLAPSE_GEOMETRY disposition=consumedUnowned"
                + " reason=\(reason)"
                + " source=\(source)"
                + " stepDelta=\(String(format: "%.1f", contentHeightDelta))"
                + " cumulativeDelta=\(String(format: "%.1f", cumulativeContentHeightDelta)) "
                + chatBottomTraceState
        )
        return .consumedUnowned
    }

    private func advanceAutomaticReasoningCollapseOwnerIfPossible(
        anchorID: ConversationBottomAnchorID
    ) {
        guard let owner = automaticReasoningCollapseOwner,
              owner.id.anchorID == anchorID,
              currentConversationBottomAnchorID == anchorID,
              anchorID.messageIDs.last == owner.identity.tailMessageID,
              messageFramesAnchorID == anchorID,
              messageFrameGeneration > owner.checkpoint.frameGeneration,
              let tailFrame = messageFrames[owner.identity.tailMessageID],
              tailFrame != owner.checkpoint.frame,
              tailFrame.height < owner.checkpoint.frame.height - 2,
              nativeViewportHeight > 0,
              tailFrame.maxY > 0,
              tailFrame.minY < nativeViewportHeight,
              let scrollView = chatScrollViewBox.scrollView,
              ObjectIdentifier(scrollView)
                == owner.checkpoint.scrollViewIdentity,
              scrollView.window != nil,
              !nativeScrollHasActiveTouch(scrollView),
              !isUserDrivenNativeScrollMotionInFlight else { return }

        if !owner.didRequestBottomRearm {
            requestAutomaticReasoningCollapseBottomRearm(
                ownerID: owner.id,
                reason: "concreteTailReady",
                frameGeneration: messageFrameGeneration,
                tailHeight: tailFrame.height
            )
            return
        }

        guard owner.didAcknowledgeBottomRearm,
              currentUIKitBottomState?.isAtBottom == true else { return }

        automaticReasoningCollapseOwner = nil
        automaticReasoningCollapseRearmRequest = nil
        automaticReasoningCollapseOwnerWatchdogTask?.cancel()
        automaticReasoningCollapseOwnerWatchdogTask = nil
        automaticReasoningCollapseOwnerLifecycle &+= 1
        lastMeasuredAtBottom = true
        lastMeasuredNearBottom = true
        lastKnownNearBottom = true
        ChatBottomTrace.log(
            "REASONING_COLLAPSE_OWNER_COMPLETE"
                + " generation=\(owner.id.generation)"
                + " frameGeneration=\(messageFrameGeneration)"
                + " height=\(String(format: "%.1f", tailFrame.height))"
                + " appliedY=\(String(format: "%.1f", owner.appliedOffsetY)) "
                + chatBottomTraceState
        )
    }

    private func acknowledgeAutomaticReasoningCollapseBottomRearm(
        _ ownerID: AutomaticReasoningCollapseOwnerID
    ) {
        guard var owner = automaticReasoningCollapseOwner,
              owner.id == ownerID,
              automaticReasoningCollapseRearmRequest?.ownerID == ownerID,
              automaticReasoningCollapseRearmRequest?.attempt
                == owner.bottomRearmAttempt,
              owner.didRequestBottomRearm else { return }
        owner.didAcknowledgeBottomRearm = true
        automaticReasoningCollapseOwner = owner
        ChatBottomTrace.log(
            "REASONING_COLLAPSE_OWNER_REARM_ACK"
                + " generation=\(owner.id.generation) "
                + chatBottomTraceState
        )
        advanceAutomaticReasoningCollapseOwnerIfPossible(
            anchorID: owner.id.anchorID
        )
    }

    private func requestAutomaticReasoningCollapseBottomRearm(
        ownerID: AutomaticReasoningCollapseOwnerID,
        reason: String,
        frameGeneration: UInt64? = nil,
        tailHeight: CGFloat? = nil
    ) {
        guard var owner = automaticReasoningCollapseOwner,
              owner.id == ownerID,
              owner.bottomRearmAttempt < 4 else { return }
        owner.didRequestBottomRearm = true
        owner.didAcknowledgeBottomRearm = false
        owner.bottomRearmAttempt &+= 1
        automaticReasoningCollapseOwner = owner
        automaticReasoningCollapseRearmRequest =
            AutomaticReasoningCollapseRearmRequest(
                ownerID: owner.id,
                attempt: owner.bottomRearmAttempt
            )
        ChatBottomTrace.log(
            "REASONING_COLLAPSE_OWNER_REARM_REQUEST"
                + " generation=\(owner.id.generation)"
                + " attempt=\(owner.bottomRearmAttempt)"
                + " reason=\(reason)"
                + (frameGeneration.map { " frameGeneration=\($0)" } ?? "")
                + (tailHeight.map {
                    " height=\(String(format: "%.1f", $0))"
                } ?? "")
                + " " + chatBottomTraceState
        )
    }

    private func scheduleAutomaticReasoningCollapseOwnerWatchdog(
        ownerID: AutomaticReasoningCollapseOwnerID
    ) {
        automaticReasoningCollapseOwnerWatchdogTask?.cancel()
        automaticReasoningCollapseOwnerWatchdogTask = Task { @MainActor in
            let delays = [120, 180, 260, 340]
            for delay in delays {
                do {
                    try await Task.sleep(for: .milliseconds(delay))
                } catch {
                    return
                }
                guard let owner = automaticReasoningCollapseOwner,
                      owner.id == ownerID else { return }
                let attemptBeforeAdvance = owner.bottomRearmAttempt
                advanceAutomaticReasoningCollapseOwnerIfPossible(
                    anchorID: ownerID.anchorID
                )
                guard let currentOwner = automaticReasoningCollapseOwner,
                      currentOwner.id == ownerID else { return }
                if currentOwner.bottomRearmAttempt == attemptBeforeAdvance,
                   currentOwner.didRequestBottomRearm {
                    requestAutomaticReasoningCollapseBottomRearm(
                        ownerID: ownerID,
                        reason: currentOwner.didAcknowledgeBottomRearm
                            ? "watchdogBottomPending"
                            : "watchdogAckPending"
                    )
                }
            }
            guard automaticReasoningCollapseOwner?.id == ownerID else { return }
            abandonAutomaticReasoningCollapseOwnerFailClosed(
                ownerID: ownerID,
                reason: "boundedWatchdogExpired"
            )
        }
    }

    private func clearAutomaticReasoningCollapseAuthorization(reason: String) {
        let hadAuthorizationOrCheckpoint =
            automaticReasoningCollapseAuthorization != nil
            || automaticReasoningExpandedCheckpoint != nil
        automaticReasoningCollapseAuthorizationWatchdogTask?.cancel()
        automaticReasoningCollapseAuthorizationWatchdogTask = nil
        automaticReasoningCollapseAuthorizationGeneration &+= 1
        automaticReasoningCollapseAuthorization = nil
        automaticReasoningExpandedCheckpoint = nil
        automaticReasoningCollapseAuthorizationDeadline = nil
        automaticReasoningCollapseAuthorizationSampleCount = 0
        guard hadAuthorizationOrCheckpoint else { return }
        ChatBottomTrace.log(
            "REASONING_COLLAPSE_AUTHORIZATION_CLEAR reason=\(reason) "
                + chatBottomTraceState
        )
    }

    private func abandonAutomaticReasoningCollapseOwnerForChangedTailIdentityIfNeeded()
        -> Bool {
        guard let owner = automaticReasoningCollapseOwner,
              !owner.didAcknowledgeBottomRearm,
              currentConversationBottomAnchorID == owner.id.anchorID else {
            return false
        }
        let stillMatchesStableIdentity: Bool
        if let tailMessage = model.messages.last,
           tailMessage.id == owner.identity.tailMessageID,
           let lastSegment = tailMessage.reasoningSegments.last,
           lastSegment.id == owner.identity.segmentID,
           lastSegment.finishedAt == owner.identity.finishedAt {
            stillMatchesStableIdentity = true
        } else {
            stillMatchesStableIdentity = false
        }
        guard !stillMatchesStableIdentity else { return false }
        abandonAutomaticReasoningCollapseOwnerFailClosed(
            ownerID: owner.id,
            reason: "stableTailIdentityChangedBeforeTailAck"
        )
        return true
    }

    private func abandonAutomaticReasoningCollapseOwnerFailClosed(
        ownerID: AutomaticReasoningCollapseOwnerID,
        reason: String
    ) {
        guard let owner = automaticReasoningCollapseOwner,
              owner.id == ownerID else { return }
        clearAutomaticReasoningCollapseAuthorization(reason: reason)
        automaticReasoningCollapseOwnerWatchdogTask?.cancel()
        automaticReasoningCollapseOwnerWatchdogTask = nil
        automaticReasoningCollapseRearmRequest = nil
        automaticReasoningCollapseOwner = nil
        automaticReasoningCollapseOwnerLifecycle &+= 1
        // The modifier already released persistent edge semantics during the
        // physical claim. Keep that user-owned position and disable ordinary
        // auto-follow so an unusually slow concrete-tail acknowledgement can
        // never turn into a later semantic jump or a blank viewport.
        autoFollowEngaged = false
        ChatBottomTrace.log(
            "REASONING_COLLAPSE_OWNER_ABANDON"
                + " generation=\(owner.id.generation)"
                + " tail=\(ChatBottomTrace.shortID(owner.identity.tailMessageID))"
                + " reason=\(reason) autoFollow=false "
                + chatBottomTraceState
        )
    }

    private func cancelAutomaticReasoningCollapseOwner(reason: String) {
        clearAutomaticReasoningCollapseAuthorization(reason: reason)
        automaticReasoningCollapseOwnerWatchdogTask?.cancel()
        automaticReasoningCollapseOwnerWatchdogTask = nil
        automaticReasoningCollapseRearmRequest = nil
        guard let owner = automaticReasoningCollapseOwner else { return }
        automaticReasoningCollapseOwner = nil
        automaticReasoningCollapseOwnerLifecycle &+= 1
        ChatBottomTrace.log(
            "REASONING_COLLAPSE_OWNER_CANCEL"
                + " generation=\(owner.id.generation)"
                + " tail=\(ChatBottomTrace.shortID(owner.identity.tailMessageID))"
                + " reason=\(reason) "
                + chatBottomTraceState
        )
    }

    private func completeFreshConversationBottomHandoffIfNeeded() {
        guard isFreshConversationFollowSuppressed,
              model.messages.last?.role == .assistant else { return }
        // End only the behavioral suppression. The separate top-start marker
        // remains alive until this conversation is left, so enabling 4458's
        // accepted follow paths cannot replace the ScrollView's initial-anchor
        // branch or erase a user-driven detached state.
        newConversationFollowSuppressionID = nil
    }

    private func updateNativeNearBottom(_ isNearBottom: Bool, isAtBottom: Bool) {
        lastMeasuredNearBottom = isNearBottom
        guard lastKnownNearBottom != isNearBottom else { return }
        lastKnownNearBottom = isNearBottom
        // Let a user-driven drag (and its natural deceleration) finish on its
        // own.  The keyboard-open retry below waits for this measurement when
        // needed; re-engaging native bottom pinning here would snap the last
        // part of the drag and fight the keyboard-dismissal animation.
        if isAtBottom,
           !model.hasLaterMessages,
           !isUserScrollActive,
           !isMessageTargetNavigationOwned,
           !ownsCurrentDoubleEdgeNavigation {
            // A row jump can start before its first frame leaves the bottom.
            // Keep that sample from replacing the requested row with a bottom scroll.
            if let request = navigationRequest,
               request.positionRequest == currentConversationPositionRequest,
               request.action == .previousUserMessage || request.action == .nextUserMessage {
                return
            }
            autoFollowEngaged = allowsConversationAutoFollow
        }
    }

    private var isNativeScrollMotionInFlight: Bool {
        if isNativeScrollPhaseActive || isVerticalScrollGestureActive {
            return true
        }
        guard let scrollView = chatScrollViewBox.scrollView else { return false }
        return scrollView.isTracking || scrollView.isDragging || scrollView.isDecelerating
    }

    private var isUserDrivenNativeScrollMotionInFlight: Bool {
        if isVerticalScrollGestureActive {
            return true
        }
        if let scrollView = chatScrollViewBox.scrollView,
           scrollView.isTracking || scrollView.isDragging || scrollView.isDecelerating {
            return true
        }
        // Do not fall back to SwiftUI's generic active phase here: `.animating`
        // is programmatic and can overlap the tail of an old user-motion lease.
        // The gesture plus concrete UIScrollView flags cover touch and inertia.
        return false
    }

    private func updateNativeBottomState(
        anchorID: ConversationBottomAnchorID,
        isAtBottom: Bool,
        isNearBottom: Bool
    ) {
        guard currentConversationBottomAnchorID == anchorID else { return }
        updateQuickReturnToBottomVisibility(
            isAtBottom: isAtBottom,
            isNearBottom: isNearBottom
        )
        let positionRequest = anchorID.positionRequest
        if lastMeasuredAtBottom != isAtBottom || lastMeasuredNearBottom != isNearBottom {
            ChatBottomTrace.log(
                "GEOMETRY_EDGE conv=\(ChatBottomTrace.shortID(positionRequest.conversationID))"
                    + " req=\(positionRequest.request)"
                    + " at=\(lastMeasuredAtBottom)->\(isAtBottom)"
                    + " near=\(lastMeasuredNearBottom)->\(isNearBottom) "
                    + chatBottomTraceState
            )
        }
        #if DEBUG
        navigationStressLog(
            "geometry \(model.selectedConversation?.title ?? "?") req=\(positionRequest.request) "
                + "at=\(isAtBottom) near=\(isNearBottom)"
        )
        #endif
        lastMeasuredAtBottom = isAtBottom
        updateNativeNearBottom(isNearBottom, isAtBottom: isAtBottom)
        if !isNearBottom, isUserDrivenNativeScrollMotionInFlight {
            offscreenStreamingDisplayState.didUserDetachFromTail = true
        }
        updateOffscreenStreamingDisplayLease(
            isAtBottom: isAtBottom,
            isNearBottom: isNearBottom
        )
        advanceAutomaticReasoningCollapseOwnerIfPossible(anchorID: anchorID)
        if isAtBottom,
           !isNativeScrollMotionInFlight {
            if pendingKeyboardDismissalDeadline != nil {
                ChatBottomTrace.log("KEYBOARD_PENDING_GEOMETRY_EXACT mode=hide " + chatBottomTraceState)
                resumePendingKeyboardDismissalViewportPinIfPossible()
            } else if pendingKeyboardViewportPin != nil {
                ChatBottomTrace.log("KEYBOARD_PENDING_GEOMETRY_EXACT mode=open " + chatBottomTraceState)
                consumePendingKeyboardViewportPinIfPossible(isAtBottom: true)
            }
        }
        if let request = model.pendingUserMessageSendPositionRequest,
           keyboardUnifiedSendHandoff?.requestID == request.id {
            _ = finishKeyboardUnifiedSendHandoffIfReady(request)
        }
        finishConversationReturnIfConcreteTailIsAtBottom(anchorID: anchorID)
    }

    private func updateNativeScrollPhaseActivityState(
        anchorID: ConversationBottomAnchorID,
        isActive: Bool,
        isAtBottom: Bool,
        isNearBottom: Bool
    ) {
        guard currentConversationBottomAnchorID == anchorID else { return }
        updateQuickReturnToBottomVisibility(
            isAtBottom: isAtBottom,
            isNearBottom: isNearBottom
        )
        isNativeScrollPhaseActive = isActive
        ChatBottomTrace.log(
            "NATIVE_PHASE_ACTIVE value=\(isActive) exact=\(isAtBottom) near=\(isNearBottom) "
                + chatBottomTraceState
        )
        guard !isActive else { return }

        // Phase context is the authoritative final sample. Keep it independent
        // from the user-motion `armed` lease so programmatic navigation can
        // settle queued keyboard work too.
        lastMeasuredAtBottom = isAtBottom
        lastMeasuredNearBottom = isNearBottom
        if let request = model.pendingUserMessageSendPositionRequest,
           keyboardUnifiedSendHandoff?.requestID == request.id {
            _ = finishKeyboardUnifiedSendHandoffIfReady(request)
        }
        advanceAutomaticReasoningCollapseOwnerIfPossible(anchorID: anchorID)
        if let pendingKeyboardViewportPin,
           pendingKeyboardViewportPinHasReachedBottom(pendingKeyboardViewportPin) {
            // A keyboard viewport change can make the new geometry look far
            // from bottom before our compensating position request runs. The
            // revision-scoped pre-transition token is the authoritative fact.
            isUserScrollActive = false
            consumePendingKeyboardViewportPinIfPossible(isAtBottom: isAtBottom)
            if self.pendingKeyboardViewportPin != nil {
                scheduleKeyboardNativeSettleWatcher()
            }
            finishConversationReturnIfConcreteTailIsAtBottom(anchorID: anchorID)
            return
        }
        if isAtBottom {
            lastKnownNearBottom = true
            if pendingKeyboardDismissalDeadline != nil {
                resumePendingKeyboardDismissalViewportPinIfPossible()
            } else {
                consumePendingKeyboardViewportPinIfPossible(isAtBottom: true)
            }
        } else if isNearBottom {
            // SwiftUI can publish idle one layout pass before the rubber-band's
            // final exact geometry. Keep the token bounded by the settle watcher;
            // it still cannot commit without a strict exact-bottom sample.
            if pendingKeyboardViewportPin != nil || pendingKeyboardDismissalDeadline != nil {
                scheduleKeyboardNativeSettleWatcher()
            } else if let navigationRequest,
                      navigationRequest.action != .bottom {
                keyboardBottomFollowIntent = false
            }
        } else {
            // The idle phase context is captured before both phase callbacks run.
            // When a keyboard presentation waits for bottom rubber-band motion,
            // the motion callback can consume the authorized token and restore
            // bottom following first. Do not let the second callback immediately
            // revoke that fresh intent with the same pre-pin far geometry.
            let preservesAcceptedKeyboardFollow = model.isComposerFocused
                && keyboardBottomFollowIntent
                && autoFollowEngaged
                && !isUserScrollActive
            if preservesAcceptedKeyboardFollow {
                ChatBottomTrace.log(
                    "KEYBOARD_FOLLOW_PRESERVE reason=staleIdleFar "
                        + chatBottomTraceState
                )
            } else {
                pendingKeyboardViewportPin = nil
                pendingKeyboardDismissalDeadline = nil
                keyboardBottomFollowIntent = false
                cancelKeyboardNativeSettleWatcher()
            }
        }
        finishConversationReturnIfConcreteTailIsAtBottom(anchorID: anchorID)
    }

    private func updateQuickReturnToBottomVisibility(
        isAtBottom: Bool,
        isNearBottom: Bool
    ) {
        let wasVisible = isQuickReturnToBottomVisible
        defer {
            if wasVisible != isQuickReturnToBottomVisible {
                ChatBottomTrace.log(
                    "QUICK_BOTTOM_VISIBLE value=\(isQuickReturnToBottomVisible) "
                        + chatBottomTraceState
                )
            }
        }
        // One geometry event reads one window state.
        let hasLaterMessages = model.hasLaterMessages
        if isAtBottom && !hasLaterMessages {
            isQuickReturnToBottomVisible = false
        } else if hasLaterMessages || !isNearBottom {
            // Keyboard layout and streaming growth can publish new geometry
            // before bottom-follow motion has landed. That intermediate distance
            // is not a departure while the existing bottom owner still holds it.
            // Native touch, history and navigation revoke this same ownership;
            // an already visible control still waits for exact-bottom geometry.
            if !hasLaterMessages,
               shouldKeepNativeBottomPosition {
                ChatBottomTrace.log(
                    "QUICK_BOTTOM_APPEAR_DEFERRED reason=bottomFollowOwner "
                        + chatBottomTraceState
                )
                return
            }
            // The new question or the keyboard can create temporary distance
            // before a reading turn reaches its destination. A drag takes over
            // immediately, and the normal idle event checks the final distance.
            if !wasVisible, !hasLaterMessages,
               let turn = model.heldReadingTurn,
               nativeTranscriptDriver.isPositioningReadingTurn(turn.firstMessageID) {
                return
            }
            // Reading mode can lift the tail with the keyboard without
            // owning automatic follow. Ignore its intermediate distance and
            // stale samples already overtaken by UIKit. Drag cancels the
            // motion; the existing idle callback rechecks the final edge.
            if !wasVisible, !hasLaterMessages,
               nativeTranscriptDriver.externalViewportMotion ||
                (isComposerKeyboardPresented && currentUIKitBottomState?.isNearBottom == true) {
                return
            }
            // The native near-bottom band is the appearance hysteresis. Once
            // visible, the control remains through inertia and navigation;
            // only exact latest-bottom geometry hides it.
            isQuickReturnToBottomVisible = true
        }
    }

    private func beginSystemScrollToTop(
        anchorID: ConversationBottomAnchorID
    ) {
        guard currentConversationBottomAnchorID == anchorID else { return }
        cancelCodeDisclosure(reason: "systemScrollToTop")
        cancelAutomaticReasoningCollapseOwner(reason: "systemScrollToTop")
        ChatBottomTrace.log("SYSTEM_TOP_BEGIN " + chatBottomTraceState)
        // A status-bar tap has no SwiftUI DragGesture phase, so explicitly
        // give it the same reading-position ownership as a real upward drag.
        // The matching idle callback below will finish this bounded lease.
        isNativeVerticalScrollMotionArmed = true
        updateNativeScrollMotionState(
            anchorID: anchorID,
            phase: .animating,
            isAtBottom: false,
            isNearBottom: false
        )
    }

    /// Shared by SwiftUI intent and UIKit's actual pan ownership. A diagonal
    /// start may miss the intent gate even though the transcript begins dragging.
    private func prepareForChatUserScroll() {
        cancelMessageReplacementLanding()
        cancelAutomaticReasoningCollapseOwner(
            reason: "userDrag"
        )
        cancelMessageTargetNavigationForUserInteraction()
        invalidateVersionReplacement(reason: "userDrag")
        ChatBottomTrace.log(
            "DRAG_BEGIN willInvalidate=\(pendingKeyboardDismissalDeadline == nil)"
                + " willCancelKeyboardTask=\(keyboardViewportPinTask != nil) "
                + chatBottomTraceState
        )
        cancelMessageNavigationForUserInteraction(reason: "userDrag")
        navigationAnchorMessageID = nil
        cancelUserMessageSendPositioning(consumingPendingRequest: true)
    }

    private func armChatUserScrollMotion() {
        isNativeVerticalScrollMotionArmed = true
        if isPositioningCurrentConversation {
            cancelConversationReturnPositioning()
        }
        lastKnownNearBottom = false
        updateNavigationVisibility(isScrolling: true)
        handleScrollActivity(
            isScrolling: true,
            isNearBottom: false
        )
    }

    private func updateNativeScrollMotionState(
        anchorID: ConversationBottomAnchorID,
        phase: NativeChatScrollPhase,
        isAtBottom: Bool,
        isNearBottom: Bool
    ) {
        guard currentConversationBottomAnchorID == anchorID else { return }
        let isScrolling = phase != .idle
        // Tracking includes taps and long presses. Only an actual native pan
        // (or its inertia) supplies the missing user-position ownership. Keep
        // drawer direction arbitration independent from this scroll lease.
        if (phase == .interacting || phase == .decelerating),
           !isNativeVerticalScrollMotionArmed {
            prepareForChatUserScroll()
            armChatUserScrollMotion()
            ChatBottomTrace.log("NATIVE_USER_SCROLL_CLAIM phase=\(phase) " + chatBottomTraceState)
        }
        if isScrolling, !isNearBottom {
            offscreenStreamingDisplayState.didUserDetachFromTail = true
        }
        updateOffscreenStreamingDisplayLease(
            isScrolling: isScrolling,
            isAtBottom: isAtBottom,
            isNearBottom: isNearBottom
        )
        if isScrolling {
            cancelMessageReplacementLanding()
            cancelCodeDisclosure(reason: "nativeUserMotion")
            cancelAutomaticReasoningCollapseOwner(reason: "nativeUserMotion")
        }
        if !isScrolling {
            reconcileSwiftUIGestureWithNativeTouchStateIfNeeded(chatScrollViewBox.scrollView)
        }
        if isScrolling,
           !isNativeVerticalScrollMotionArmed,
           streamingFollowTouchPauseAnchorID == nil,
           shouldPauseStreamingFollowOnNativeTouch {
            streamingFollowTouchPauseAnchorID = anchorID
            ChatBottomTrace.log(
                "STREAM_TOUCH_PAUSE_BEGIN exact=\(isAtBottom) near=\(isNearBottom) "
                    + chatBottomTraceState
            )
            // Native tracking starts before SwiftUI's vertical DragGesture
            // reaches its eight-point classification. Reuse the established
            // user-scroll cancellation path so no queued follow survives until
            // touch-up.
            lastKnownNearBottom = false
            handleScrollActivity(
                isScrolling: true,
                isAtBottom: isAtBottom,
                isNearBottom: false
            )
            return
        }
        if !isScrolling,
           streamingFollowTouchPauseAnchorID == anchorID,
           !isNativeVerticalScrollMotionArmed {
            streamingFollowTouchPauseAnchorID = nil
            ChatBottomTrace.log(
                "STREAM_TOUCH_PAUSE_END exact=\(isAtBottom) near=\(isNearBottom) "
                    + chatBottomTraceState
            )
            // Exact bottom is the only safe no-motion re-arm. If stream growth
            // moved the legal bottom while held, the existing off-bottom idle
            // path remains detached instead of submitting a touch-up jump.
            handleScrollActivity(
                isScrolling: false,
                isAtBottom: isAtBottom,
                isNearBottom: isNearBottom
            )
            return
        }
        if isNativeVerticalScrollMotionArmed,
           streamingFollowTouchPauseAnchorID == anchorID {
            // The established drag/deceleration owner takes over once vertical
            // intent is concrete; its ordinary idle path performs final re-arm.
            streamingFollowTouchPauseAnchorID = nil
        }
        if isScrolling,
           isNativeVerticalScrollMotionArmed,
           isMessageTargetNavigationOwned {
            cancelMessageTargetNavigationForUserInteraction()
        }
        let userWasActive = isUserScrollActive
        ChatBottomTrace.log(
            "ROOT_PHASE scrolling=\(isScrolling) exact=\(isAtBottom) near=\(isNearBottom) "
                + chatBottomTraceState
        )
        guard isNativeVerticalScrollMotionArmed else {
            ChatBottomTrace.log(
                "ROOT_PHASE_DROP reason=unarmed scrolling=\(isScrolling) exact=\(isAtBottom) near=\(isNearBottom) "
                    + chatBottomTraceState
            )
            return
        }
        // The finger lifts before native inertia ends. Keep the transient panel
        // available through deceleration, then start its hide delay at true idle.
        updateNavigationVisibility(isScrolling: isScrolling)
        let didFinishUserMotionAtBottom = !isScrolling
            && isAtBottom
        // A DragGesture ends when the finger lifts, before UIScrollView's
        // inertial deceleration or rubber-band return has actually stopped.
        // Let the native scroll phase own this lifetime so auto-follow is
        // restored from the final geometry without changing scroll physics.
        lastMeasuredAtBottom = isAtBottom
        lastMeasuredNearBottom = isNearBottom
        handleViewportScrollActivity(
            isScrolling: isScrolling,
            isAtBottom: isAtBottom,
            isNearBottom: isNearBottom
        )
        if didFinishUserMotionAtBottom,
           !model.hasLaterMessages,
           !ownsCurrentDoubleEdgeNavigation,
           hasCurrentConcreteLatestBottomContent {
            // Restore edge identity after the native motion is completely
            // finished, while the content is already at the exact bottom.
            // This is early enough for the next keyboard transition but has
            // no position delta and cannot interrupt momentum or a tap stop.
            nativeBottomEdgeRearmRequest &+= 1
            ChatBottomTrace.log(
                "EDGE_REARM_REQUEST value=\(nativeBottomEdgeRearmRequest) exact=\(isAtBottom)"
                    + " userBefore=\(userWasActive) userAfter=\(isUserScrollActive) "
                    + chatBottomTraceState
            )
        }
        guard !isScrolling else { return }
        if !didFinishUserMotionAtBottom {
            let reason = !isAtBottom ? "notExact" : "userInactive"
            ChatBottomTrace.log(
                "ROOT_IDLE_NO_REARM reason=\(reason) exact=\(isAtBottom) near=\(isNearBottom)"
                    + " userBefore=\(userWasActive) userAfter=\(isUserScrollActive) "
                    + chatBottomTraceState
            )
        }
        isNativeVerticalScrollMotionArmed = false
        updateOffscreenStreamingDisplayLease(
            isScrolling: false,
            isAtBottom: isAtBottom,
            isNearBottom: isNearBottom
        )
        schedulePendingMessageNavigationPromotion()
        if let pendingKeyboardViewportPin,
           pendingKeyboardViewportPinHasReachedBottom(pendingKeyboardViewportPin) {
            isUserScrollActive = false
            consumePendingKeyboardViewportPinIfPossible(isAtBottom: isAtBottom)
            if self.pendingKeyboardViewportPin != nil {
                scheduleKeyboardNativeSettleWatcher()
            }
            return
        }
        // The settle watcher can accept this opening before the deferred idle
        // sample is delivered. That sample still describes the pre-pin offset
        // in the smaller keyboard viewport. Preserve the newly accepted owner,
        // as the phase-activity callback already does for the same stale sample.
        if !isAtBottom, model.isComposerFocused,
           keyboardBottomFollowIntent, autoFollowEngaged, !isUserScrollActive,
           pendingKeyboardViewportPin == nil,
           pendingKeyboardDismissalDeadline == nil {
            ChatBottomTrace.log(
                "KEYBOARD_FOLLOW_PRESERVE reason=acceptedBeforeIdle "
                    + chatBottomTraceState
            )
            return
        }
        if model.isComposerFocused,
           pendingKeyboardViewportPin == nil,
           pendingKeyboardDismissalDeadline == nil {
            keyboardBottomFollowIntent = isAtBottom
        }
        if isAtBottom {
            resumePendingKeyboardDismissalViewportPinIfPossible()
        } else if isNearBottom {
            if pendingKeyboardViewportPin != nil || pendingKeyboardDismissalDeadline != nil {
                scheduleKeyboardNativeSettleWatcher()
            }
        } else {
            pendingKeyboardDismissalDeadline = nil
            pendingKeyboardViewportPin = nil
            keyboardBottomFollowIntent = false
            cancelKeyboardNativeSettleWatcher()
        }
    }

    private func handleConversationBottomAnchorFrame(
        _ snapshot: ConversationBottomAnchorFrame?,
        using scrollProxy: ChatTranscriptProxy,
        source: String = "state"
    ) {
        StreamLayoutWorkProbe.hit("root.handleBottomFrame")
        var outcome = "invalid"
        defer {
            if StreamLayoutWorkProbe.enabled {
                StreamLayoutWorkProbe.hit("bottom.source." + source)
                StreamLayoutWorkProbe.hit("bottom.outcome." + outcome)
            }
        }
        guard let snapshot,
              snapshot.anchorID == currentConversationBottomAnchorID,
              snapshot.frame != .zero else { return }
        if let requestID = activeCodeLayoutRequestID,
           snapshot.layoutRequestID != requestID { return }
        VersionFlashTrace.recordOnce(
            "sentinel-\(snapshot.positionRequest.conversationID)-\(snapshot.positionRequest.request)",
            "SENTINEL_FRAME"
                + " conv=\(VersionFlashTrace.identifierToken(snapshot.positionRequest.conversationID))"
                + " req=\(snapshot.positionRequest.request)"
                + " rows=\(snapshot.anchorID.messageIDs.count)"
                + " tail=\(snapshot.anchorID.messageIDs.last.map(VersionFlashTrace.identifierToken) ?? "nil")"
                + " minY=\(String(format: "%.1f", Double(snapshot.frame.minY)))"
                + " maxY=\(String(format: "%.1f", Double(snapshot.frame.maxY)))"
                + " height=\(String(format: "%.1f", Double(snapshot.frame.height)))"
                + " drawerSemantic=\(model.isDrawerPresented)"
                + " tailFrame=\(snapshot.anchorID.messageIDs.last.map { messageFrames[$0] != nil } ?? false)"
        )
        if StreamLayoutWorkProbe.enabled {
            StreamLayoutWorkProbe.hit(latestConversationBottomAnchorFrame == snapshot
                ? "bottom.sameSnapshot" : "bottom.changedSnapshot")
        }
        latestConversationBottomAnchorFrame = snapshot
        let hadAutomaticCollapseOwner =
            automaticReasoningCollapseOwner?.id.anchorID == snapshot.anchorID
        advanceAutomaticReasoningCollapseOwnerIfPossible(
            anchorID: snapshot.anchorID
        )
        if hadAutomaticCollapseOwner
            || automaticReasoningCollapseOwner?.id.anchorID == snapshot.anchorID {
            outcome = "reasoningOwner"
            ChatBottomTrace.log(
                "REASONING_COLLAPSE_OWNER_DEFER source=bottomAnchor "
                    + chatBottomTraceState
            )
            return
        }
        #if DEBUG
        navigationStressLog(
            "anchor \(model.selectedConversation?.title ?? "?") req=\(snapshot.positionRequest.request) "
                + "min=\(snapshot.frame.minY) max=\(snapshot.frame.maxY) viewport=\(nativeViewportHeight) "
                + "drawer=\(model.isDrawerPresented) positioning=\(isPositioningCurrentConversation)"
        )
        #endif
        let holdsDrawerForConcreteTail =
            shouldHoldDrawerForConcreteConversationTail(
                for: snapshot.anchorID
            )
        if !holdsDrawerForConcreteTail {
            // Preserve the accepted path for every non-closing drawer state,
            // iOS 17, regeneration, navigation, and ordinary content update.
            onConversationContentReady(snapshot.positionRequest.conversationID)
        } else {
            VersionFlashTrace.recordOnce(
                "drawerTailGate-\(snapshot.positionRequest.conversationID)-\(snapshot.positionRequest.request)",
                "DRAWER_TAIL_GATE_WAIT"
                    + " conv=\(VersionFlashTrace.identifierToken(snapshot.positionRequest.conversationID))"
                    + " req=\(snapshot.positionRequest.request)"
                    + " tail=\(snapshot.anchorID.messageIDs.last.map(VersionFlashTrace.identifierToken) ?? "nil")"
            )
        }
        completeFreshConversationBottomHandoffIfNeeded()
        guard !model.isDrawerPresented || holdsDrawerForConcreteTail else {
            outcome = "drawer"
            return
        }


        // After readiness is committed, ordinary geometry updates have no
        // readiness transition left to perform. The only later completion is
        // conversation return, which still needs its concrete-tail checks.
        // Keep sentinel delivery, collapse ownership, drawer notification and
        // fresh-send handoff above this gate so their event order is unchanged.
        if nativeConversationContentReadyAnchorID == snapshot.anchorID,
           !isPositioningCurrentConversation,
           !holdsDrawerForConcreteTail {
            outcome = "alreadyReadySkipped"
            return
        }
        StreamLayoutWorkProbe.hit("bottom.concreteReadinessCheck")

        // Readiness requires an actual measured tail in the current native
        // publication, independently of the inexpensive bottom spacer.
        if needsNativeTailMeasurement(for: snapshot.anchorID) {
            outcome = "unmeasuredTail"
            return
        }

        // Regeneration replaces a tall selected reply with a new streaming
        // tail without starting a conversation-return handoff. Neither an old
        // spacer coordinate nor a new height estimate proves that the new
        // reply has been measured. Keep native readiness withheld
        // until this exact message revision has both a concrete tail row and a
        // bottom sentinel intersecting the current viewport. The existing
        // one-shot proxy follow performs the recovery; native `.bottom` takes
        // ownership only after those two revision-scoped geometry facts agree.
        if            nativeConversationContentReadyAnchorID != snapshot.anchorID,
           shouldKeepNativeBottomPosition,
           !isPositioningCurrentConversation,
           model.isConversationStreaming(snapshot.positionRequest.conversationID),
           let tailMessageID = snapshot.anchorID.messageIDs.last,
           let tailMessage = model.messages.last,
           tailMessage.id == tailMessageID,
           tailMessage.role == .assistant,
           tailMessage.versionGroupID != nil,
           tailMessage.version > 0 {
            let tailFrame = messageFramesAnchorID == snapshot.anchorID
                ? messageFrames[tailMessageID]
                : nil
            let tailIntersectsViewport = nativeViewportHeight > 0
                && (tailFrame.map {
                    $0.maxY > 0 && $0.minY < nativeViewportHeight
                } ?? false)
            let sentinelIntersectsViewport = nativeViewportHeight > 0
                && snapshot.frame.maxY > 0
                && snapshot.frame.minY < nativeViewportHeight

            if !tailIntersectsViewport || !sentinelIntersectsViewport {
                outcome = "regenerationRecovery"
                let tailFrameDescription = tailFrame.map {
                    "\(String(format: "%.1f", $0.minY))...\(String(format: "%.1f", $0.maxY))"
                } ?? "nil"
                ChatBottomTrace.log(
                    "STREAM_READY_DEFER reason=tailOrSentinelOutsideViewport"
                        + " tailFrame=\(tailFrameDescription)"
                        + " anchorMinY=\(String(format: "%.1f", snapshot.frame.minY))"
                        + " anchorMaxY=\(String(format: "%.1f", snapshot.frame.maxY))"
                        + " viewport=\(String(format: "%.1f", nativeViewportHeight)) "
                        + chatBottomTraceState
                )
                scheduleConcreteStreamingTailRecovery(
                    anchorID: snapshot.anchorID,
                    tailMessageID: tailMessageID,
                    using: scrollProxy
                )
                return
            }

            // A geometry callback can close the acknowledgement while the
            // coalesced proxy task is still waiting for its executor turn.
            // Cancel that now-redundant writer before native readiness resets
            // the edge, so recovery cannot land a late second bottom command.
            streamingTailRecoveryTask?.cancel()
            streamingTailRecoveryTask = nil
            ChatBottomTrace.log(
                "STREAM_READY_ACK reason=concreteTailAndSentinelInViewport"
                    + " tail=\(ChatBottomTrace.shortID(tailMessageID))"
                    + " anchorMaxY=\(String(format: "%.1f", snapshot.frame.maxY))"
                    + " viewport=\(String(format: "%.1f", nativeViewportHeight)) "
                    + chatBottomTraceState
            )
        }

        // A sentinel is only a coordinate. Non-empty readiness additionally
        // requires the exact latest-window tail row to have a valid frame in
        // this same revision; estimated cell geometry is not sufficient.
        guard !model.hasLaterMessages,
              hasConcreteTailFrame(for: snapshot.anchorID) else {
            outcome = "missingLatestTail"
            ChatBottomTrace.log(
                "CONTENT_READY_DEFER reason=concreteLatestTailMissing "
                    + chatBottomTraceState
            )
            return
        }

        outcome = nativeConversationContentReadyAnchorID == snapshot.anchorID
            ? "alreadyReady" : "becameReady"
        if nativeConversationContentReadyAnchorID != snapshot.anchorID {
            VersionFlashTrace.recordOnce(
                "contentReady-\(snapshot.positionRequest.conversationID)-\(snapshot.positionRequest.request)",
                "CONTENT_READY_COMMIT"
                    + " conv=\(VersionFlashTrace.identifierToken(snapshot.positionRequest.conversationID))"
                    + " req=\(snapshot.positionRequest.request)"
                    + " rows=\(snapshot.anchorID.messageIDs.count)"
                    + " tail=\(snapshot.anchorID.messageIDs.last.map(VersionFlashTrace.identifierToken) ?? "nil")"
                    + " tailFrame=\(snapshot.anchorID.messageIDs.last.map { messageFrames[$0] != nil } ?? false)"
            )
            ChatBottomTrace.log(
                "CONTENT_READY_KEY conv=\(ChatBottomTrace.shortID(snapshot.positionRequest.conversationID))"
                    + " req=\(snapshot.positionRequest.request)"
                    + " rows=\(snapshot.anchorID.messageIDs.count)"
                    + " anchorMaxY=\(String(format: "%.1f", snapshot.frame.maxY))"
                    + " viewport=\(String(format: "%.1f", nativeViewportHeight)) "
                    + chatBottomTraceState
            )
            // The current conversation's bottom frame has completed a layout
            // pass. Bottom-follow requests can now use this publication.
            nativeConversationContentReadyAnchorID = snapshot.anchorID
            if isPositioningCurrentConversation {
                let readyAnchorID = snapshot.anchorID
                Task { @MainActor in
                    // Let the modifier consume the readiness value and perform
                    // its native edge pin before checking the real UIScrollView.
                    await Task.yield()
                    finishConversationReturnIfConcreteTailIsAtBottom(anchorID: readyAnchorID)
                }
            }
        }
        if holdsDrawerForConcreteTail {
            VersionFlashTrace.record(
                "DRAWER_TAIL_GATE_ACK"
                    + " conv=\(VersionFlashTrace.identifierToken(snapshot.positionRequest.conversationID))"
                    + " req=\(snapshot.positionRequest.request)"
                    + " tail=\(snapshot.anchorID.messageIDs.last.map(VersionFlashTrace.identifierToken) ?? "nil")"
            )
            onConversationContentReady(snapshot.positionRequest.conversationID)
        }
        finishConversationReturnIfConcreteTailIsAtBottom(anchorID: snapshot.anchorID)
    }

    private func isCurrentDrawerCoveredConversationReturn(
        _ anchorID: ConversationBottomAnchorID
    ) -> Bool {
        model.isDrawerPresented
            && currentConversationBottomAnchorID == anchorID
            && model.selectedConversationID
                == anchorID.positionRequest.conversationID
            && model.conversationBottomReturnTargetID
                == anchorID.positionRequest.conversationID
            && isConversationDrawerClosePending(
                anchorID.positionRequest.conversationID
            )
            && isPositioningCurrentConversation
    }

    private func shouldHoldDrawerForConcreteConversationTail(
        for anchorID: ConversationBottomAnchorID
    ) -> Bool {
        return isCurrentDrawerCoveredConversationReturn(anchorID)
    }

    private func hasConcreteTailFrame(
        for anchorID: ConversationBottomAnchorID
    ) -> Bool {
        guard currentConversationBottomAnchorID == anchorID,
              let tailMessageID = anchorID.messageIDs.last else { return false }
        // Native geometry includes only current, measured, mounted message
        // hosts. Read that same publication directly during static entry;
        // no separate latched acknowledgement or SwiftUI state relay is needed.
        if isPositioningCurrentConversation,
           !model.selectedConversationIsStreaming,
           let geometry = nativeTranscriptDriver.latestGeometry,
           geometry.sessionID == AnyHashable(anchorID.positionRequest.conversationID),
           geometry.publicationID == AnyHashable(NativeChatPublicationID(
               anchorID: anchorID, layoutRequestID: activeCodeLayoutRequestID
           )),
           let frame = geometry.frames[tailMessageID],
           frame.minX.isFinite, frame.minY.isFinite, frame.maxY.isFinite,
           frame.width.isFinite, frame.height.isFinite,
           frame.width > 0, frame.height > 0 {
            return true
        }
        return validConcreteMessageFrame(
            tailMessageID,
            anchorID: anchorID
        ) != nil
    }

    private func finishConversationReturnIfConcreteTailIsAtBottom(
        anchorID: ConversationBottomAnchorID
    ) {
        guard isPositioningCurrentConversation,
              currentConversationBottomAnchorID == anchorID,
              nativeConversationContentReadyAnchorID == anchorID,
              hasConcreteTailFrame(for: anchorID),
              !isNativeScrollMotionInFlight,
              currentUIKitBottomState?.isAtBottom == true else { return }
        finishConversationReturnPositioning(for: anchorID.positionRequest.conversationID)
    }

    private func needsNativeTailMeasurement(for anchorID: ConversationBottomAnchorID) -> Bool {
        !hasConcreteTailFrame(for: anchorID)
    }

    private func updateNavigationVisibility(isScrolling: Bool) {
        navigationHideTask?.cancel()
        navigationHideTask = nil
        guard model.preferences.mobileMessageNavButtonsMode == .scroll else { return }
        if isScrolling {
            showTransientNavigation = true
            return
        }
        navigationHideTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(1100))
            guard !Task.isCancelled else { return }
            showTransientNavigation = false
        }
    }

    private func keepNavigationVisibleBriefly() {
        guard model.preferences.mobileMessageNavButtonsMode == .scroll else { return }
        showTransientNavigation = true
        updateNavigationVisibility(isScrolling: false)
    }

    private var navigationLandingAnchor: UnitPoint {
        UnitPoint(x: 0.5, y: 0.10)
    }

    private var navigationGuideY: CGFloat {
        min(max(64, nativeViewportHeight * 0.10), 92)
    }

    private func prepareMessageNavigation(for action: MessageNavigationAction) {
        if case .message = action {
            // The favorites card already acknowledges the tap immediately.
        } else {
            model.performCardHaptic()
        }
        cancelUserMessageSendPositioning(consumingPendingRequest: true)
        pendingKeyboardViewportPin = nil
        pendingKeyboardDismissalDeadline = nil
        keyboardBottomFollowIntent = false
        cancelKeyboardNativeSettleWatcher()
        invalidateKeyboardDismissalTransition()
        lastKnownNearBottom = false
        lastMeasuredNearBottom = false
        lastMeasuredAtBottom = false
        autoFollowEngaged = false
        isUserScrollActive = false
        isNativeVerticalScrollMotionArmed = false
        cancelConversationReturnPositioning()
        userScrollIdleTask?.cancel()
        streamingTailRecoveryTask?.cancel()
        keyboardViewportPinTask?.cancel()
    }

    @MainActor
    private final class NativeTranscriptPublicationWaiter {
        var continuation: CheckedContinuation<Bool, Never>?
        var geometrySubscription: AnyCancellable?
        var phaseSubscription: AnyCancellable?
        var deadline: Task<Void, Never>?

        func finish(_ result: Bool) {
            guard let continuation else { return }
            self.continuation = nil
            geometrySubscription?.cancel()
            geometrySubscription = nil
            phaseSubscription?.cancel()
            phaseSubscription = nil
            deadline?.cancel()
            deadline = nil
            continuation.resume(returning: result)
        }
    }

    private func awaitNativeNavigationPublication(
        _ anchorID: ConversationBottomAnchorID,
        request: MessageNavigationRequest,
        requiredTarget: (messageID: UUID, minY: CGFloat)? = nil,
        requiresUnpaddedEnd: Bool = false
    ) async -> Bool {
        let publication = NativeChatPublicationID(
            anchorID: anchorID,
            layoutRequestID: activeCodeLayoutRequestID
        )
        func isCurrent() -> Bool {
            navigationRequest == request
                && currentConversationBottomAnchorID == anchorID
                && currentConversationPositionRequest == request.positionRequest
                && activeCodeLayoutRequestID == publication.layoutRequestID
                && !hasConcreteNativeUserScrollOwnership
                && !model.isDrawerPresented
        }
        return await awaitNativeTranscriptPublication(
            publication, requiredTarget: requiredTarget, requiresUnpaddedEnd: requiresUnpaddedEnd,
            isCurrent: isCurrent
        )
    }

    /// Await the actual native publication before handing it a command. The
    /// same bounded acknowledgement serves navigation and send ownership;
    /// queued main-loop turns alone cannot prove a hosted revision arrived.
    private func awaitNativeTranscriptPublication(
        _ publication: NativeChatPublicationID,
        requiredTarget: (messageID: UUID, minY: CGFloat)? = nil,
        requiresUnpaddedEnd: Bool = false,
        isCurrent: @escaping @MainActor () -> Bool
    ) async -> Bool {
        func matches(_ geometry: NativeChatScrollGeometry?) -> Bool {
            guard let geometry,
                  !requiresUnpaddedEnd || geometry.readingTurnID == nil,
                  geometry.publicationID == AnyHashable(publication),
                  geometry.containerSize.width > 0,
                  geometry.containerSize.height > 0,
                  let scrollView = chatScrollViewBox.scrollView,
                  scrollView === nativeTranscriptDriver.scrollView,
                  scrollView.window != nil else { return false }
            if let requiredTarget {
                // A new publication can precede the surviving hosted row's
                // final frame. Favorite entry must retain its verified landing
                // (including a clamped landing) before refreshing text coverage.
                guard let frame = geometry.frames[requiredTarget.messageID],
                      frame.minY.isFinite, frame.height.isFinite,
                      frame.height > 0,
                      abs(frame.minY - requiredTarget.minY) <= 2,
                      abs(geometry.contentOffset.y - scrollView.contentOffset.y) <= 2,
                      abs(geometry.contentSize.height - scrollView.contentSize.height) <= 2
                else { return false }
            }
            return true
        }
        guard !Task.isCancelled, isCurrent() else { return false }
        if matches(nativeTranscriptDriver.latestGeometry) { return true }
        let waiter = NativeTranscriptPublicationWaiter()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                waiter.continuation = continuation
                guard !Task.isCancelled, isCurrent() else {
                    waiter.finish(false)
                    return
                }
                waiter.geometrySubscription = nativeTranscriptDriver.geometryEvents.sink { geometry in
                    guard isCurrent() else { waiter.finish(false); return }
                    if matches(geometry) { waiter.finish(true) }
                }
                waiter.phaseSubscription = nativeTranscriptDriver.phaseEvents.sink { event in
                    if !isCurrent()
                        || event.newPhase == .tracking
                        || event.newPhase == .interacting
                        || event.newPhase == .decelerating {
                        waiter.finish(false)
                    }
                }
                // This is one bounded event acknowledgement, never a polling
                // loop, offset retry, or nominal animation-completion delay.
                waiter.deadline = Task { @MainActor in
                    try? await Task.sleep(for: .seconds(1))
                    guard !Task.isCancelled else { return }
                    waiter.finish(false)
                }
                if matches(nativeTranscriptDriver.latestGeometry) {
                    waiter.finish(true)
                }
            }
        } onCancel: {
            Task { @MainActor in waiter.finish(false) }
        }
    }

    private func nativeNavigationLandingGeometry(
        _ request: MessageNavigationRequest,
        anchorID: ConversationBottomAnchorID,
        readsCurrentNativeGeometry: Bool = false
    ) -> NativeChatScrollGeometry? {
        guard navigationRequest == request,
              currentConversationBottomAnchorID == anchorID,
              anchorID.positionRequest == request.positionRequest else { return nil }
        return currentNativeLandingGeometry(anchorID: anchorID,
            readsCurrentNativeGeometry: readsCurrentNativeGeometry)
    }

    private func currentNativeLandingGeometry(
        anchorID: ConversationBottomAnchorID,
        readsCurrentNativeGeometry: Bool = false
    ) -> NativeChatScrollGeometry? {
        // A completed bottom command can resume after another stream layout.
        // Read one current native snapshot without forcing a layout or scroll.
        let observedGeometry = readsCurrentNativeGeometry
            ? nativeTranscriptDriver.currentGeometrySnapshot()
            : nativeTranscriptDriver.latestGeometry
        #if DEBUG
        if readsCurrentNativeGeometry {
            let g = observedGeometry
            let sv = chatScrollViewBox.scrollView
            var checks: [String: Bool] = [
                "anchor": currentConversationBottomAnchorID == anchorID,
                "geometry": g != nil,
                "session": g?.sessionID == AnyHashable(model.selectedConversationID),
                "publication": g?.publicationID == AnyHashable(NativeChatPublicationID(
                    anchorID: anchorID, layoutRequestID: activeCodeLayoutRequestID)),
                "scroll": sv != nil && sv === nativeTranscriptDriver.scrollView,
                "window": sv?.window != nil,
                "touch": !nativeScrollHasActiveTouch(sv),
                "tracking": sv?.isTracking == false,
                "dragging": sv?.isDragging == false,
                "decelerating": sv?.isDecelerating == false,
                "animation": !isNativeScrollAnimating(sv)]
            if let g, let sv {
                checks.merge([
                    "finiteOffset": g.contentOffset.y.isFinite,
                    "finiteHeight": g.contentSize.height.isFinite,
                    "finiteViewport": g.containerSize.height.isFinite && g.containerSize.height > 0,
                    "finiteInsets": g.contentInsets.top.isFinite && g.contentInsets.bottom.isFinite,
                    "insetTop": abs(g.contentInsets.top - sv.adjustedContentInset.top) <= 0.5,
                    "insetBottom": abs(g.contentInsets.bottom - sv.adjustedContentInset.bottom) <= 0.5,
                    "offset": abs(g.contentOffset.y - sv.contentOffset.y) <= 2,
                    "height": abs(g.contentSize.height - sv.contentSize.height) <= 2,
                    "width": abs(g.containerSize.width - sv.bounds.width) <= 0.5,
                    "viewport": abs(g.containerSize.height - sv.bounds.height) <= 2],
                    uniquingKeysWith: { _, new in new })
            }
            FullMotionLandingProbe.record(["stage": "currentGeometry", "checks": checks,
                "rejected": checks.filter { !$0.value }.map(\.key).sorted(),
                "offset": g?.contentOffset.y ?? -999, "height": g?.contentSize.height ?? -999,
                "native": nativeTranscriptDriver.landingProbe()])
        }
        #endif
        guard currentConversationBottomAnchorID == anchorID,
              let geometry = observedGeometry,
              geometry.sessionID == AnyHashable(model.selectedConversationID),
              geometry.publicationID == AnyHashable(NativeChatPublicationID(
                anchorID: anchorID,
                layoutRequestID: activeCodeLayoutRequestID
              )),
              let scrollView = chatScrollViewBox.scrollView,
              scrollView === nativeTranscriptDriver.scrollView,
              scrollView.window != nil,
              !nativeScrollHasActiveTouch(scrollView),
              !scrollView.isTracking,
              !scrollView.isDragging,
              !scrollView.isDecelerating,
              !isNativeScrollAnimating(scrollView),
              geometry.contentOffset.y.isFinite,
              geometry.contentSize.height.isFinite,
              geometry.containerSize.height.isFinite,
              geometry.containerSize.height > 0,
              geometry.contentInsets.top.isFinite,
              geometry.contentInsets.bottom.isFinite,
              abs(geometry.contentInsets.top - scrollView.adjustedContentInset.top) <= 0.5,
              abs(geometry.contentInsets.bottom - scrollView.adjustedContentInset.bottom) <= 0.5,
              abs(geometry.contentOffset.y - scrollView.contentOffset.y) <= 2,
              abs(geometry.contentSize.height - scrollView.contentSize.height) <= 2,
              abs(geometry.containerSize.width - scrollView.bounds.width) <= 0.5,
              abs(geometry.containerSize.height - scrollView.bounds.height) <= 2 else { return nil }
        return geometry
    }

    private func isNativeEdgeBottomLanding(
        _ request: MessageNavigationRequest,
        anchorID: ConversationBottomAnchorID,
        tailMessageID: UUID
    ) -> Bool {
        guard !model.hasLaterMessages,
              anchorID.messageIDs.last == tailMessageID,
              let geometry = nativeNavigationLandingGeometry(request, anchorID: anchorID,
                readsCurrentNativeGeometry: NativeStreamMotionConfiguration.readsCurrentNavigationGeometry) else { return false }
        let accepted = hasNativeConcreteBottomLanding(geometry, tailMessageID: tailMessageID)
        #if DEBUG
        let tail = geometry.frames[tailMessageID]
        let bottom = max(-geometry.contentInsets.top,
            geometry.contentSize.height - geometry.containerSize.height + geometry.contentInsets.bottom)
        let measuredEnd = max(geometry.bottomSpacerFrame.maxY + geometry.contentOffset.y,
            geometry.minimumContentHeight)
        var checks: [String: Bool] = ["tailExists": tail != nil,
            "finiteSpacer": geometry.bottomSpacerFrame.maxY.isFinite,
            "bottomOffset": abs(geometry.contentOffset.y - bottom) <= 2,
            "measuredEnd": abs(measuredEnd - geometry.contentSize.height) <= 2]
        if let tail {
            checks["tailFinite"] = tail.minY.isFinite && tail.maxY.isFinite && tail.width.isFinite && tail.height.isFinite
            checks["tailPositive"] = tail.width > 0 && tail.height > 0
            checks["tailAboveBottom"] = tail.maxY <= geometry.containerSize.height - geometry.contentInsets.bottom + 2
            checks["tailBelowTop"] = tail.maxY > geometry.contentInsets.top
        }
        FullMotionLandingProbe.record(["stage": "concreteLanding", "accepted": accepted,
            "rejected": checks.filter { !$0.value }.map(\.key).sorted(), "checks": checks,
            "tail": String(describing: tail), "offset": geometry.contentOffset.y,
            "bottom": bottom, "height": geometry.contentSize.height, "measuredEnd": measuredEnd,
            "viewport": geometry.containerSize.height, "insetBottom": geometry.contentInsets.bottom])
        #endif
        return accepted
    }

    private func hasNativeConcreteBottomLanding(
        _ geometry: NativeChatScrollGeometry,
        tailMessageID: UUID
    ) -> Bool {
        guard let tail = geometry.frames[tailMessageID],
              tail.minY.isFinite, tail.maxY.isFinite,
              tail.width.isFinite, tail.height.isFinite,
              tail.width > 0, tail.height > 0,
              tail.maxY > geometry.contentInsets.top,
              tail.maxY <= geometry.containerSize.height - geometry.contentInsets.bottom + 2,
              geometry.bottomSpacerFrame.maxY.isFinite else { return false }
        let bottomOffset = max(
            -geometry.contentInsets.top,
            geometry.contentSize.height - geometry.containerSize.height
                + geometry.contentInsets.bottom
        )
        // Short content has legal min-height space after the intrinsic spacer.
        // Its real bottom is the native content boundary, not the spacer alone.
        let measuredContentEnd = max(
            geometry.bottomSpacerFrame.maxY + geometry.contentOffset.y,
            geometry.minimumContentHeight
        )
        return abs(geometry.contentOffset.y - bottomOffset) <= 2
            && abs(measuredContentEnd - geometry.contentSize.height) <= 2
    }

    private func scrollToTop(request: MessageNavigationRequest) {
        if request.action != .top {
            prepareMessageNavigation(for: request.action)
        }
        navigationAnchorMessageID = nil
        navigationScrollTask = Task { @MainActor in
            var didComplete = false
            var landingAnchorID: ConversationBottomAnchorID?
            defer {
                if navigationRequest == request {
                    if !didComplete, let landingAnchorID,
                       currentConversationBottomAnchorID == landingAnchorID {
                        nativeTranscriptDriver.releasePosition(userOwned: true)
                        lastKnownNearBottom = false
                        lastMeasuredNearBottom = false
                        lastMeasuredAtBottom = false
                        isUserScrollActive = true
                        autoFollowEngaged = false
                    }
                    navigationRequest = nil
                    navigationScrollTask = nil
                }
            }
            guard !Task.isCancelled,
                  navigationRequest == request,
                  currentConversationPositionRequest == request.positionRequest,
                  !hasConcreteNativeUserScrollOwnership else { return }
            nativeTranscriptDriver.releasePosition()
            if model.hasEarlierMessages {
                cancelCodeDisclosure(reason: "messageWindowChanged")
                model.loadStartMessageWindow()
            }
            let anchorID = currentConversationBottomAnchorID
            landingAnchorID = anchorID
            guard !model.hasEarlierMessages,
                  let firstID = anchorID.messageIDs.first,
                  await awaitNativeNavigationPublication(anchorID, request: request),
                  !Task.isCancelled,
                  navigationRequest == request,
                  currentConversationBottomAnchorID == anchorID,
                  !hasConcreteNativeUserScrollOwnership else { return }
            traceScrollCommand(
                source: "navigation.top",
                target: "topEdge",
                animation: "edge"
            )
            // The transcript's top edge includes the clearance above the first row.
            let completed = await nativeTranscriptDriver.scrollAndWait(to: .top, timing: .edge)
            guard completed, !Task.isCancelled,
                  !model.hasEarlierMessages,
                  let geometry = nativeNavigationLandingGeometry(request, anchorID: anchorID),
                  let frame = geometry.frames[firstID],
                  frame.minY.isFinite, frame.maxY.isFinite,
                  frame.width.isFinite, frame.height.isFinite,
                  frame.width > 0, frame.height > 0,
                  frame.maxY > geometry.contentInsets.top,
                  frame.minY < geometry.containerSize.height - geometry.contentInsets.bottom else { return }
            nativeTranscriptDriver.releasePosition(userOwned: true)
            lastKnownNearBottom = false
            lastMeasuredNearBottom = false
            lastMeasuredAtBottom = false
            isUserScrollActive = true
            autoFollowEngaged = false
            didComplete = true
        }
        keepNavigationVisibleBriefly()
    }

    private func scrollToBottom(
        using scrollProxy: ChatTranscriptProxy,
        request: MessageNavigationRequest
    ) {
        if request.action != .bottom {
            prepareMessageNavigation(for: request.action)
        }
        navigationAnchorMessageID = nil
        navigationScrollTask = Task { @MainActor in
            var didComplete = false
            var landingAnchorID: ConversationBottomAnchorID?
            defer {
                if navigationRequest == request {
                    if !didComplete, let landingAnchorID,
                       currentConversationBottomAnchorID == landingAnchorID {
                        nativeTranscriptDriver.releasePosition(userOwned: true)
                        lastKnownNearBottom = false
                        lastMeasuredNearBottom = false
                        lastMeasuredAtBottom = false
                        isUserScrollActive = true
                        autoFollowEngaged = false
                    }
                    navigationRequest = nil
                    navigationScrollTask = nil
                }
            }
            guard !Task.isCancelled,
                  navigationRequest == request,
                  currentConversationPositionRequest == request.positionRequest,
                  !hasConcreteNativeUserScrollOwnership else { return }
            let validationID = nativeTranscriptDriver.beginBottomLandingValidation()
            defer { nativeTranscriptDriver.endBottomLandingValidation(validationID) }
            nativeTranscriptDriver.releasePosition()
            // Offscreen rows have valid native semantic destinations. Only a
            // genuinely historical model window needs replacement at this edge.
            if model.hasLaterMessages {
                cancelCodeDisclosure(reason: "messageWindowChanged")
                model.loadLatestMessageWindow()
            }
            let anchorID = currentConversationBottomAnchorID
            landingAnchorID = anchorID
            guard !model.hasLaterMessages,
                  let tailMessageID = anchorID.messageIDs.last,
                  await awaitNativeNavigationPublication(anchorID, request: request),
                  !Task.isCancelled,
                  navigationRequest == request,
                  currentConversationBottomAnchorID == anchorID,
                  !hasConcreteNativeUserScrollOwnership else { return }
            if let turn = model.heldReadingTurn {
                let id = turn.firstMessageID
                if let target = nativeTranscriptDriver.readingReturnTarget(for: id) {
                    guard await nativeTranscriptDriver.scrollAndWait(to: target, timing: .edge),
                          !Task.isCancelled, navigationRequest == request,
                          currentConversationBottomAnchorID == anchorID,
                          model.heldReadingTurn?.firstMessageID == id,
                          !hasConcreteNativeUserScrollOwnership, !model.isDrawerPresented else { return }
                }
                // Only the accepted return may remove the temporary extent.
                // Wait for its layout publication before ordinary edge validation.
                model.followReadingTurn(id)
                guard await awaitNativeNavigationPublication(anchorID, request: request, requiresUnpaddedEnd: true),
                      !Task.isCancelled, navigationRequest == request,
                      currentConversationBottomAnchorID == anchorID,
                      !hasConcreteNativeUserScrollOwnership else { return }
            }
            if !isNativeEdgeBottomLanding(request, anchorID: anchorID, tailMessageID: tailMessageID) {
                traceScrollCommand(
                    source: "navigation.bottom", target: "bottomSentinel", animation: "edge"
                )
                let completed = await scrollProxy.navigate(anchorID, anchor: .bottom, timing: .edge)
                #if DEBUG
                if completed, let mode = FullMotionLandingProbe.boundaryMode() {
                    FullMotionLandingProbe.record(["stage": "boundaryInjection", "mode": mode,
                        "completed": completed, "sequence": request.sequence])
                    if mode == "cancel" {
                        cancelMessageNavigationForUserInteraction(reason: "lab-completion-boundary")
                    } else if mode == "replaceTop" {
                        requestMessageNavigation(.top)
                    }
                }
                #endif
                #if DEBUG
                let g = nativeTranscriptDriver.latestGeometry
                let sv = chatScrollViewBox.scrollView
                ChatBottomTrace.log("MOTION_NAV_RETURN completed=\(completed) cancelled=\(Task.isCancelled)"
                    + " requestMatches=\(navigationRequest == request) anchorMatches=\(currentConversationBottomAnchorID == anchorID)"
                    + " geometryCurrent=\(currentNativeLandingGeometry(anchorID: anchorID) != nil)"
                    + " landed=\(isNativeEdgeBottomLanding(request, anchorID: anchorID, tailMessageID: tailMessageID))"
                    + " gOffset=\(g?.contentOffset.y ?? -999) gHeight=\(g?.contentSize.height ?? -999)"
                    + " svOffset=\(sv?.contentOffset.y ?? -999) svHeight=\(sv?.contentSize.height ?? -999)"
                    + " tail=\(String(describing: g?.frames[tailMessageID]))"
                    + " spacer=\(String(describing: g?.bottomSpacerFrame))"
                    + " viewport=\(g?.containerSize.height ?? -999) insetBottom=\(g?.contentInsets.bottom ?? -999)"
                    + " animating=\(isNativeScrollAnimating(sv)) pinned=\(nativeTranscriptDriver.positionIsBottomPinned) "
                    + chatBottomTraceState)
                #endif
                guard completed, !Task.isCancelled,
                      isNativeEdgeBottomLanding(request, anchorID: anchorID, tailMessageID: tailMessageID) else { return }
            }
            if !allowsConversationAutoFollow {
                nativeTranscriptDriver.releasePosition()
            }
            lastKnownNearBottom = true
            lastMeasuredNearBottom = true
            lastMeasuredAtBottom = true
            isUserScrollActive = false
            autoFollowEngaged = allowsConversationAutoFollow
            didComplete = true
        }
        keepNavigationVisibleBriefly()
    }
    private func validConcreteMessageFrame(
        _ messageID: UUID,
        anchorID: ConversationBottomAnchorID
    ) -> CGRect? {
        guard currentConversationBottomAnchorID == anchorID,
              anchorID.messageIDs.contains(messageID),
              messageFramesAnchorID == anchorID,
              let frame = messageFrames[messageID],
              frame.minX.isFinite,
              frame.minY.isFinite,
              frame.maxY.isFinite,
              frame.width.isFinite,
              frame.height.isFinite,
              frame.width > 0,
              frame.height > 0 else { return nil }
        return frame
    }

    private func hasValidConcreteMessageFrames(
        for anchorID: ConversationBottomAnchorID
    ) -> Bool {
        // This synchronous check owns one current snapshot. Rebuilding the
        // message IDs for each row is redundant; every iterated ID already
        // belongs to this anchor. Never retain this snapshot across an await.
        guard currentConversationBottomAnchorID == anchorID,
              messageFramesAnchorID == anchorID else { return false }
        let frames = messageFrames
        return anchorID.messageIDs.allSatisfy { messageID in
            guard let frame = frames[messageID] else { return false }
            return frame.minX.isFinite
                && frame.minY.isFinite
                && frame.maxY.isFinite
                && frame.width.isFinite
                && frame.height.isFinite
                && frame.width > 0
                && frame.height > 0
        }
    }

    private func hasVisibleConcreteMessageFrame(
        _ messageID: UUID,
        anchorID: ConversationBottomAnchorID
    ) -> Bool {
        guard nativeViewportHeight.isFinite,
              nativeViewportHeight > 0,
              let frame = validConcreteMessageFrame(
                messageID,
                anchorID: anchorID
              ) else { return false }
        return frame.maxY > 0 && frame.minY < nativeViewportHeight
    }

    private var selectedStreamingDisplayLeaseCandidate:
        OffscreenStreamingDisplayCandidate? {
        let conversationID = model.selectedConversationID
        guard model.selectedConversationIsStreaming,
              let messageID = model.activeStreamingMessageID(
                for: conversationID
              ),
              currentConversationBottomAnchorID.messageIDs.contains(messageID)
        else { return nil }
        return OffscreenStreamingDisplayCandidate(
            conversationID: conversationID,
            messageID: messageID
        )
    }

    private func updateOffscreenStreamingDisplayLease(
        isScrolling explicitIsScrolling: Bool? = nil,
        isAtBottom explicitIsAtBottom: Bool? = nil,
        isNearBottom explicitIsNearBottom: Bool? = nil
    ) {
        guard nativeViewportHeight.isFinite,
              nativeViewportHeight > 0,
              let candidate = selectedStreamingDisplayLeaseCandidate else {
            releaseOffscreenStreamingDisplayLease(reason: "inactiveStream")
            return
        }

        if let leasedCandidate = offscreenStreamingDisplayState.candidate,
           leasedCandidate != candidate {
            releaseOffscreenStreamingDisplayLease(reason: "streamChanged")
        }

        let anchorID = currentConversationBottomAnchorID
        let tailFrame = validConcreteMessageFrame(
            candidate.messageID,
            anchorID: anchorID
        )
        let lazyTailIsBelow = messageFramesAnchorID == anchorID
            && messageFrames[candidate.messageID] == nil
        let isCurrentlySuspended =
            offscreenStreamingDisplayState.candidate == candidate
        let isScrolling = explicitIsScrolling
            ?? isUserDrivenNativeScrollMotionInFlight
        let isAtBottom = explicitIsAtBottom ?? lastMeasuredAtBottom
        let isNearBottom = explicitIsNearBottom ?? lastMeasuredNearBottom
        if !isScrolling, isAtBottom || isNearBottom {
            offscreenStreamingDisplayState.didUserDetachFromTail = false
        }
        let desiredState = OffscreenStreamingDisplayPolicy.desiredState(
            for: OffscreenStreamingDisplayPolicyInput(
                viewportHeight: nativeViewportHeight,
                userDetachedFromTail:
                    offscreenStreamingDisplayState.didUserDetachFromTail,
                isScrolling: isScrolling,
                isAtBottom: isAtBottom,
                isNearBottom: isNearBottom,
                // The live stream grows at the message's bottom edge. Using
                // minY here was the 4950 bug: minY is the top of one giant
                // reply and can be above the viewport while maxY is far below.
                liveTailMaxY: tailFrame?.maxY,
                lazyTailIsBelowViewport: lazyTailIsBelow,
                isCurrentlySuspended: isCurrentlySuspended
            )
        )

        switch desiredState {
        case .inactive:
            releaseOffscreenStreamingDisplayLease(reason: "tailApproaching")

        case .active:
            guard offscreenStreamingDisplayState.candidate != candidate else {
                return
            }
            offscreenStreamingDisplayState.candidate = candidate
            model.setStreamingTextDisplaySuspended(
                conversationID: candidate.conversationID,
                messageID: candidate.messageID,
                owner: .detachedTail,
                suspended: true
            )
            ChatBottomTrace.log(
                "OFFSCREEN_STREAM_LEASE_BEGIN"
                    + " reason=detachedTail"
                    + " conv=\(ChatBottomTrace.shortID(candidate.conversationID))"
                    + " msg=\(ChatBottomTrace.shortID(candidate.messageID))"
                    + " tailMaxY=\(tailFrame.map { String(format: "%.1f", $0.maxY) } ?? "lazy")"
                    + " viewportH=\(String(format: "%.1f", nativeViewportHeight))"
            )
        }
    }

    private func releaseOffscreenStreamingDisplayLease(reason: String) {
        guard let candidate = offscreenStreamingDisplayState.candidate else {
            if selectedStreamingDisplayLeaseCandidate == nil {
                offscreenStreamingDisplayState.didUserDetachFromTail = false
            }
            return
        }
        offscreenStreamingDisplayState.candidate = nil
        offscreenStreamingDisplayState.didUserDetachFromTail = false
        model.setStreamingTextDisplaySuspended(
            conversationID: candidate.conversationID,
            messageID: candidate.messageID,
            owner: .detachedTail,
            suspended: false
        )
        ChatBottomTrace.log(
            "OFFSCREEN_STREAM_LEASE_END"
                + " reason=\(reason)"
                + " prior=detachedTail"
                + " conv=\(ChatBottomTrace.shortID(candidate.conversationID))"
                + " msg=\(ChatBottomTrace.shortID(candidate.messageID))"
        )
    }

    private var canLoadMessageWindow: Bool {
        // Read the existing native interaction gate only inside paging events.
        // Do not subscribe the transcript body to drawer presentation/progress.
        guard let scrollView = chatScrollViewBox.scrollView,
              scrollView.window != nil,
              scrollView.isScrollEnabled,
              nativeViewportHeight.isFinite,
              nativeViewportHeight > 0,
              messageReplacementRequest == nil,
              messageReplacementLandingTask == nil,
              !isPositioningCurrentConversation,
              !isUserMessageSendPositioning,
              !isMessageTargetNavigationOwned,
              !ownsCurrentDoubleEdgeNavigation,
              automaticReasoningCollapseOwner == nil else { return false }
        // The collection admits paging only from actual drag/deceleration.
        // Business owners above still fence changes to the model's 20/360 window.
        return true
    }

    private func scrollToMessage(
        _ messageID: UUID,
        using scrollProxy: ChatTranscriptProxy,
        request: MessageNavigationRequest
    ) {
        guard let targetRequest = selectedMessageTargetNavigationRequest,
              targetRequest.messageID == messageID,
              targetRequest.conversationPositionRequest
                == request.positionRequest.request,
              model.messages.contains(where: { $0.id == messageID }) else {
            navigationRequest = nil
            navigationScrollTask = nil
            return
        }

        let hostAnchorID = currentConversationBottomAnchorID
        let hostHasEarlierMessages = model.hasEarlierMessages
        let hostHasLaterMessages = model.hasLaterMessages
        guard hostAnchorID.positionRequest == request.positionRequest else {
            navigationRequest = nil
            navigationScrollTask = nil
            return
        }

        let targetHostID = conversationMessageHostID(for: messageID)
        let isGeneration = targetRequest.regenerationSourceMessageID != nil
        let usesGenerationFade = isGeneration
            && messageViewportTransitionCoordinator.owns(requestID: targetRequest.id)
        let usesFavoriteCover = targetRequest.usesCoveredViewportTransition
            && messageViewportTransitionCoordinator.owns(requestID: targetRequest.id)
        prepareMessageNavigation(for: request.action)
        navigationAnchorMessageID = messageID
        navigationScrollTask = Task { @MainActor in
            var didVerifyLanding = false
            defer {
                if usesGenerationFade {
                    messageViewportTransitionCoordinator.reveal(requestID: targetRequest.id, reason: "generationNavigationEnded")
                }
                if navigationRequest == request {
                    navigationRequest = nil
                    navigationScrollTask = nil
                }
            }
            await awaitNextMainQueueTurn()
            await Task.yield()
            guard !Task.isCancelled,
                  navigationRequest == request,
                  currentConversationBottomAnchorID == hostAnchorID,
                  model.hasEarlierMessages == hostHasEarlierMessages,
                  model.hasLaterMessages == hostHasLaterMessages,
                  model.messages.contains(where: { $0.id == messageID }) else {
                return
            }

            if isGeneration || targetRequest.usesCoveredViewportTransition {
                traceScrollCommand(
                    source: "navigation.messageTarget",
                    target: "messageHost:\(ChatBottomTrace.shortID(messageID))",
                    animation: isGeneration ? "immediateGenerationTarget" : "favoriteTarget"
                )
                guard await scrollProxy.animate(
                    targetHostID, anchor: .top, duration: 0, timing: .smooth
                ) else { return }
                await awaitNextMainQueueTurn()
            } else {
                traceScrollCommand(
                    source: "navigation.messageTarget",
                    target: "messageHost:\(ChatBottomTrace.shortID(messageID))",
                    animation: "system"
                )
                guard await scrollProxy.navigate(targetHostID, anchor: .top) else { return }
            }
            guard !Task.isCancelled,
                  navigationRequest == request,
                  currentConversationPositionRequest == request.positionRequest else {
                return
            }

            didVerifyLanding = await settleMessageTargetLanding(
                messageID,
                request: request,
                anchorID: hostAnchorID
            )
            guard didVerifyLanding,
                  !Task.isCancelled,
                  navigationRequest == request,
                  currentConversationPositionRequest == request.positionRequest,
                  model.pendingMessageTargetNavigationRequest == targetRequest else {
                ChatBottomTrace.log(
                    "MESSAGE_TARGET_LANDING_RETRY"
                        + " message=\(ChatBottomTrace.shortID(messageID)) "
                        + chatBottomTraceState
                )
                return
            }
            let regenerationSourceMessageID =
                targetRequest.regenerationSourceMessageID
            if isCoveredFavoriteTargetRequest(targetRequest) {
                guard messageFramesAnchorID == hostAnchorID,
                      let landingFrame = messageFrames[messageID],
                      landingFrame.minY.isFinite else { return }
                var loadedEarlierWindow = false
                if model.hasEarlierMessages {
                    // The isolated target window deliberately has no estimated
                    // rows above the landing coordinate. Once that coordinate
                    // is verified, prepend one ordinary history page behind the
                    // still-active cover and restore the target as the visible
                    // top anchor before releasing navigation ownership. Relying
                    // on the existing top-edge preference here is insufficient:
                    // it already reported this frame while target navigation
                    // owned paging, so ownership release alone does not emit a
                    // second preference change.
                    loadedEarlierWindow = model.loadEarlierMessages()
                    if loadedEarlierWindow {
                        await Task.yield()
                        guard !Task.isCancelled,
                              navigationRequest == request,
                              currentConversationPositionRequest
                                == request.positionRequest,
                              model.pendingMessageTargetNavigationRequest
                                == targetRequest,
                              model.messages.contains(where: {
                                  $0.id == messageID
                              }) else {
                            return
                        }
                        guard await awaitNativeNavigationPublication(
                            currentConversationBottomAnchorID, request: request,
                            requiredTarget: (messageID, landingFrame.minY)
                        ) else { return }
                    }
                }
                guard !Task.isCancelled,
                      navigationRequest == request,
                      model.pendingMessageTargetNavigationRequest == targetRequest,
                      let scrollView = chatScrollViewBox.scrollView,
                      scrollView === nativeTranscriptDriver.scrollView,
                      scrollView.window != nil else { return }
                // Prepending history moves an unchanged text host after the
                // offset notification. Refresh its final viewport coverage
                // once while the favorite cover still owns the transition.
                MessageTextViewportDrawing.refreshAfterLayout(in: scrollView)
                concreteFavoriteTargetMessageID = nil
                landedMessageTargetRequest = nil
                model.consumeMessageTargetNavigationRequest(targetRequest.id)
                ChatBottomTrace.log(
                    "FAVORITE_TARGET_OWNERSHIP_RELEASED"
                        + " outcome=success"
                        + " earlierWindowLoaded=\(loadedEarlierWindow)"
                        + " request=\(ChatBottomTrace.shortID(targetRequest.id))"
                        + " message=\(ChatBottomTrace.shortID(targetRequest.messageID)) "
                        + chatBottomTraceState
                )
            } else {
                if targetRequest.readsReplyFromStart && model.preferences.readsRepliesFromStart {
                    // The accepted regeneration hands its existing row directly
                    // to the reading turn, also when a later reply still exists.
                    landedMessageTargetRequest = nil
                    navigationAnchorMessageID = nil
                } else {
                    landedMessageTargetRequest = targetRequest
                }
                model.consumeMessageTargetNavigationRequest(targetRequest.id)
            }
            if let regenerationSourceMessageID {
                let readingStartID = targetRequest.readsReplyFromStart ? messageID : nil
                if targetRequest.sendsEditedMessageAfterLanding {
                    model.sendEditedMessage(regenerationSourceMessageID, readingFrom: readingStartID)
                } else {
                    model.regenerateResponse(around: regenerationSourceMessageID, readingFrom: readingStartID)
                }
            }
            if usesFavoriteCover || usesGenerationFade {
                await awaitNextMainQueueTurn()
                await Task.yield()
                if usesGenerationFade {
                    // Staging the reply replaces a real row asynchronously.
                    // Reveal only after that publication reaches the transcript.
                    _ = await awaitNativeNavigationPublication(currentConversationBottomAnchorID, request: request)
                }
                messageViewportTransitionCoordinator.reveal(requestID: targetRequest.id,
                    reason: usesGenerationFade ? "generationRowsPublished" : "favoriteTargetLanded")
            }
        }
        keepNavigationVisibleBriefly()
    }

    private func isCurrentMessageTargetNavigation(
        _ messageID: UUID,
        request: MessageNavigationRequest,
        anchorID: ConversationBottomAnchorID
    ) -> Bool {
        navigationRequest == request
            && request.action == .message(messageID)
            && currentConversationBottomAnchorID == anchorID
            && model.messages.contains(where: { $0.id == messageID })
    }

    private func messageTargetLandingWasInterrupted(
        _ scrollView: UIScrollView
    ) -> Bool {
        nativeScrollHasActiveTouch(scrollView)
            || scrollView.isTracking
            || scrollView.isDragging
            || scrollView.isDecelerating
            || isVerticalScrollGestureActive
            || isNativeVerticalScrollMotionArmed
            || isUserScrollActive
    }

    private func stableMessageTargetLandingSnapshot(
        _ messageID: UUID,
        request: MessageNavigationRequest,
        anchorID: ConversationBottomAnchorID
    ) async -> MessageTargetLandingSnapshot? {
        var previousSnapshot: MessageTargetLandingSnapshot?
        var consecutiveStablePasses = 0

        for attempt in 0..<75 {
            if attempt == 0 {
                await awaitNextMainQueueTurn()
            } else {
                try? await Task.sleep(for: .milliseconds(16))
            }
            guard !Task.isCancelled,
                  isCurrentMessageTargetNavigation(
                      messageID,
                      request: request,
                      anchorID: anchorID
                  ),
                  let scrollView = chatScrollViewBox.scrollView,
                  scrollView.bounds.height > 0 else {
                return nil
            }
            guard !messageTargetLandingWasInterrupted(scrollView) else {
                ChatBottomTrace.log(
                    "MESSAGE_TARGET_CORRECTION_DROP"
                        + " reason=userMotion"
                        + " message=\(ChatBottomTrace.shortID(messageID)) "
                        + chatBottomTraceState
                )
                return nil
            }
            guard let snapshot = messageTargetLandingSnapshot(
                messageID,
                anchorID: anchorID,
                scrollView: scrollView
            ) else {
                previousSnapshot = nil
                consecutiveStablePasses = 0
                continue
            }

            if let previousSnapshot,
               snapshot.isStable(comparedTo: previousSnapshot) {
                consecutiveStablePasses += 1
            } else {
                consecutiveStablePasses = 1
            }
            previousSnapshot = snapshot
            guard consecutiveStablePasses >= 3 else { continue }

            // Confirm landing from the native target frame, content size,
            // viewport and content offset rather than the animation flag alone.
            // Requiring them all to agree across multiple samples keeps a real
            // animation moving, but does not let a stale native flag block the
            // exact-message correction forever.
            if isNativeScrollAnimating(scrollView) {
                ChatBottomTrace.log(
                    "MESSAGE_TARGET_ANIMATION_FLAG_BYPASSED"
                        + " message=\(ChatBottomTrace.shortID(messageID)) "
                        + chatBottomTraceState
                )
            }
            return snapshot
        }

        ChatBottomTrace.log(
            "MESSAGE_TARGET_CORRECTION_DROP"
                + " reason=unstableGeometry"
                + " message=\(ChatBottomTrace.shortID(messageID)) "
                + chatBottomTraceState
        )
        return nil
    }

    private func messageTargetLandingSnapshot(
        _ messageID: UUID,
        anchorID: ConversationBottomAnchorID,
        scrollView: UIScrollView
    ) -> MessageTargetLandingSnapshot? {
        guard messageFramesAnchorID == anchorID,
              let targetFrame = messageFrames[messageID] else {
            return nil
        }
        let snapshot = MessageTargetLandingSnapshot(
            scrollViewIdentity: ObjectIdentifier(scrollView),
            targetFrame: targetFrame,
            contentSize: scrollView.contentSize,
            viewportSize: scrollView.bounds.size,
            contentOffset: scrollView.contentOffset,
            insetTop: scrollView.adjustedContentInset.top,
            insetBottom: scrollView.adjustedContentInset.bottom
        )
        return snapshot.isFinite ? snapshot : nil
    }

    private func settleMessageTargetLanding(
        _ messageID: UUID,
        request: MessageNavigationRequest,
        anchorID: ConversationBottomAnchorID
    ) async -> Bool {
        for _ in 0..<3 {
            guard let landingSnapshot = await stableMessageTargetLandingSnapshot(
                messageID,
                request: request,
                anchorID: anchorID
            ) else {
                continue
            }
            guard let expectation = applyMessageTargetLandingCorrection(
                landingSnapshot,
                messageID: messageID,
                request: request,
                anchorID: anchorID
            ) else {
                continue
            }
            if await confirmMessageTargetLanding(
                messageID,
                expectedMinY: expectation.expectedMinY,
                wasClamped: expectation.wasClamped,
                request: request,
                anchorID: anchorID
            ) {
                return true
            }
        }
        return false
    }

    private func applyMessageTargetLandingCorrection(
        _ snapshot: MessageTargetLandingSnapshot,
        messageID: UUID,
        request: MessageNavigationRequest,
        anchorID: ConversationBottomAnchorID
    ) -> (expectedMinY: CGFloat, wasClamped: Bool)? {
        guard isCurrentMessageTargetNavigation(
            messageID,
            request: request,
            anchorID: anchorID
        ),
              let scrollView = chatScrollViewBox.scrollView,
              scrollView.bounds.height > 0,
              !messageTargetLandingWasInterrupted(scrollView) else {
            return nil
        }
        guard let liveSnapshot = messageTargetLandingSnapshot(
            messageID,
            anchorID: anchorID,
            scrollView: scrollView
        ),
              liveSnapshot.isStable(comparedTo: snapshot) else {
            ChatBottomTrace.log(
                "MESSAGE_TARGET_CORRECTION_DROP"
                    + " reason=geometryChangedBeforeApply"
                    + " message=\(ChatBottomTrace.shortID(messageID)) "
                + chatBottomTraceState
            )
            return nil
        }

        let minimumOffsetY = -liveSnapshot.insetTop
        let maximumOffsetY = max(
            minimumOffsetY,
            liveSnapshot.contentSize.height
                - liveSnapshot.viewportSize.height
                + liveSnapshot.insetBottom
        )
        let requestedOffsetY: CGFloat
        if selectedMessageTargetNavigationRequest?.readsReplyFromStart == true,
           model.preferences.readsRepliesFromStart {
            guard let offset = nativeTranscriptDriver.readingTurnOffset(for: messageID) else { return nil }
            requestedOffsetY = offset
        } else {
            requestedOffsetY = liveSnapshot.contentOffset.y + liveSnapshot.targetFrame.minY - navigationGuideY
        }
        let correctedOffsetY = min(
            max(requestedOffsetY, minimumOffsetY),
            maximumOffsetY
        )
        guard requestedOffsetY.isFinite,
              correctedOffsetY.isFinite else {
            return nil
        }

        let appliedDistance = correctedOffsetY - liveSnapshot.contentOffset.y
        let wasClamped = abs(correctedOffsetY - requestedOffsetY) > 0.75
        let expectedMinY = liveSnapshot.targetFrame.minY - appliedDistance
        ChatBottomTrace.log(
            "MESSAGE_TARGET_CORRECTION"
                + " message=\(ChatBottomTrace.shortID(messageID))"
                + " frameMinY=\(String(format: "%.1f", liveSnapshot.targetFrame.minY))"
                + " requestedOffsetY=\(String(format: "%.1f", requestedOffsetY))"
                + " delta=\(String(format: "%.1f", appliedDistance))"
                + " clamped=\(wasClamped) "
                + chatBottomTraceState
        )
        guard abs(appliedDistance) > 1 else {
            return (expectedMinY, wasClamped)
        }

        traceScrollCommand(
            source: "navigation.messageTargetCorrection",
            target: "messageHost:\(ChatBottomTrace.shortID(messageID))",
            animation: "disabled"
        )
        UIView.performWithoutAnimation {
            scrollView.setContentOffset(
                CGPoint(
                    x: liveSnapshot.contentOffset.x,
                    y: correctedOffsetY
                ),
                animated: false
            )
        }
        return (expectedMinY, wasClamped)
    }

    private func confirmMessageTargetLanding(
        _ messageID: UUID,
        expectedMinY: CGFloat,
        wasClamped: Bool,
        request: MessageNavigationRequest,
        anchorID: ConversationBottomAnchorID
    ) async -> Bool {
        var previousConfirmedSnapshot: MessageTargetLandingSnapshot?
        var consecutiveStablePasses = 0
        for attempt in 0..<45 {
            if attempt == 0 {
                await awaitNextMainQueueTurn()
            } else {
                try? await Task.sleep(for: .milliseconds(16))
            }
            guard !Task.isCancelled,
                  isCurrentMessageTargetNavigation(
                      messageID,
                      request: request,
                      anchorID: anchorID
                  ),
                  let scrollView = chatScrollViewBox.scrollView,
                  scrollView.bounds.height > 0 else {
                return false
            }
            guard !messageTargetLandingWasInterrupted(scrollView) else {
                return false
            }
            guard let snapshot = messageTargetLandingSnapshot(
                messageID,
                anchorID: anchorID,
                scrollView: scrollView
            ) else {
                previousConfirmedSnapshot = nil
                consecutiveStablePasses = 0
                continue
            }
            let error = abs(snapshot.targetFrame.minY - expectedMinY)
            let isVisible = snapshot.targetFrame.maxY > 1
                && snapshot.targetFrame.minY < snapshot.viewportSize.height - 1
            guard error <= 2.5, isVisible else {
                previousConfirmedSnapshot = nil
                consecutiveStablePasses = 0
                continue
            }
            if let previousConfirmedSnapshot,
               snapshot.isStable(comparedTo: previousConfirmedSnapshot) {
                consecutiveStablePasses += 1
            } else {
                consecutiveStablePasses = 1
            }
            previousConfirmedSnapshot = snapshot
            guard consecutiveStablePasses >= 3 else { continue }
            ChatBottomTrace.log(
                "MESSAGE_TARGET_LANDING_VERIFIED"
                    + " message=\(ChatBottomTrace.shortID(messageID))"
                    + " minY=\(String(format: "%.1f", snapshot.targetFrame.minY))"
                    + " expected=\(String(format: "%.1f", expectedMinY))"
                    + " error=\(String(format: "%.2f", error))"
                    + " clamped=\(wasClamped) "
                    + " stablePasses=\(consecutiveStablePasses) "
                    + chatBottomTraceState
            )
            return true
        }
        return false
    }

    private func scrollToAdjacentUserMessage(
        direction: Int,
        using scrollProxy: ChatTranscriptProxy,
        request: MessageNavigationRequest
    ) {
        let indexedUsers = model.messages.enumerated().compactMap { index, message in
            message.role == .user ? (index, message.id) : nil
        }
        guard !indexedUsers.isEmpty else {
            if direction < 0 {
                scrollToTop(request: request)
            } else {
                scrollToBottom(using: scrollProxy, request: request)
            }
            return
        }

        let storedAnchor = navigationAnchorMessageID.flatMap { id in
            model.messages.firstIndex { $0.id == id }
        }
        let geometryTarget: (offset: Int, element: UUID)? = storedAnchor == nil
            ? (direction < 0
                ? indexedUsers.last(where: { entry in
                    guard let frame = messageFrames[entry.1] else { return false }
                    return frame.minY < navigationGuideY - 6
                })
                : indexedUsers.first(where: { entry in
                    guard let frame = messageFrames[entry.1] else { return false }
                    return frame.minY > navigationGuideY + 6
                }))
            : nil
        let visibleIndexes = messageFrames.compactMap { id, frame -> Int? in
            let isVisible = frame.maxY >= 0
                && (nativeViewportHeight <= 0 || frame.minY <= nativeViewportHeight - 110)
            guard isVisible else { return nil }
            return model.messages.firstIndex { $0.id == id }
        }.sorted()
        let referenceIndex = storedAnchor
            ?? (direction < 0 ? visibleIndexes.first : visibleIndexes.last)
            ?? (direction < 0 ? model.messages.count : -1)

        let target = geometryTarget ?? (direction < 0
            ? indexedUsers.last(where: { $0.0 < referenceIndex })
            : indexedUsers.first(where: { $0.0 > referenceIndex }))
        guard let target else {
            navigationAnchorMessageID = nil
            if direction < 0 {
                scrollToTop(request: request)
            } else {
                scrollToBottom(using: scrollProxy, request: request)
            }
            return
        }

        let hostAnchorID = currentConversationBottomAnchorID
        let hostHasLaterMessages = model.hasLaterMessages
        guard hostAnchorID.positionRequest == request.positionRequest else { return }
        let targetHostID = conversationMessageHostID(
            for: target.1
        )
        prepareMessageNavigation(for: request.action)
        navigationAnchorMessageID = target.1
        navigationScrollTask = Task { @MainActor in
            await Task.yield()
            guard !Task.isCancelled,
                  navigationRequest == request,
                  currentConversationBottomAnchorID == hostAnchorID,
                  model.hasLaterMessages == hostHasLaterMessages else { return }
            guard model.messages.contains(where: { $0.id == target.1 }) else {
                navigationRequest = nil
                navigationScrollTask = nil
                return
            }
            traceScrollCommand(
                source: "navigation.adjacentUser",
                target: "messageHost:\(ChatBottomTrace.shortID(target.1))",
                animation: "system"
            )
            guard await scrollProxy.navigate(targetHostID, anchor: navigationLandingAnchor) else {
                if navigationRequest == request {
                    navigationRequest = nil
                    navigationScrollTask = nil
                }
                return
            }
            guard !Task.isCancelled,
                  navigationRequest == request,
                  currentConversationPositionRequest == request.positionRequest else { return }
            navigationRequest = nil
            navigationScrollTask = nil
        }
        keepNavigationVisibleBriefly()
    }

    private func handleScrollActivity(
        isScrolling: Bool,
        isAtBottom: Bool? = nil,
        isNearBottom: Bool
    ) {
        lastKnownNearBottom = isNearBottom
        if isMessageTargetNavigationOwned {
            autoFollowEngaged = false
            return
        }
        if ownsCurrentDoubleEdgeNavigation {
            autoFollowEngaged = false
            return
        }

        if isScrolling {
            keyboardViewportPinTask?.cancel()
            keyboardViewportPinTask = nil
            // A keyboard dismissal requested during native bottom bounce must
            // survive until the scroll phase reaches its real idle boundary.
            if pendingKeyboardDismissalDeadline == nil,
               pendingKeyboardViewportPin == nil {
                invalidateKeyboardDismissalTransition()
            }
            userScrollIdleTask?.cancel()
            userScrollIdleTask = nil
            streamingTailRecoveryTask?.cancel()
            streamingTailRecoveryTask = nil
            conversationReturnTask?.cancel()
            conversationReturnTask = nil
            isUserScrollActive = true
            if !isNearBottom {
                autoFollowEngaged = false
            }
            return
        }

        if isAtBottom ?? isNearBottom {
            userScrollIdleTask?.cancel()
            userScrollIdleTask = nil
            isUserScrollActive = false
            autoFollowEngaged = allowsConversationAutoFollow
                && !model.hasLaterMessages
                && hasCurrentConcreteLatestBottomContent
        } else {
            scheduleUserScrollIdleReset()
        }
    }

    private func handleViewportScrollActivity(
        isScrolling: Bool,
        isAtBottom: Bool,
        isNearBottom: Bool
    ) {
        if isMessageTargetNavigationOwned {
            lastKnownNearBottom = isNearBottom
            autoFollowEngaged = false
            return
        }
        if keyboardScrollActivityIgnoreUntil > Date() {
            ChatBottomTrace.log(
                "SCROLL_IGNORE scrolling=\(isScrolling) exact=\(isAtBottom) near=\(isNearBottom)"
                    + " userBefore=\(isUserScrollActive) gesture=\(isVerticalScrollGestureActive)"
                    + " armed=\(isNativeVerticalScrollMotionArmed)"
                    + " remaining=\(ChatBottomTrace.remaining(until: keyboardScrollActivityIgnoreUntil))"
            )
            if isAtBottom,
               !model.hasLaterMessages,
               !ownsCurrentDoubleEdgeNavigation,
               hasCurrentConcreteLatestBottomContent {
                lastKnownNearBottom = true
                autoFollowEngaged = allowsConversationAutoFollow
            } else if model.hasLaterMessages || ownsCurrentDoubleEdgeNavigation {
                autoFollowEngaged = false
            }
            isUserScrollActive = false
            return
        }
        handleScrollActivity(
            isScrolling: isScrolling,
            isAtBottom: isAtBottom,
            isNearBottom: isNearBottom
        )
    }

    private func deletionLandingTargetID(for message: ChatMessage) -> UUID? {
        guard message.role == .assistant else { return nil }
        return model.deletionLandingUserMessageID(
            before: message.id,
            in: message.conversationID
        )
    }

    private func performMessageViewportEdit(_ request: MessageReplacementViewportRequest) {
        switch request.edit {
        case .replacement(let message, let replacement):
            model.selectVersion(replacement.version, for: message.id)
        case .deletion(let message, let allVersions):
            performMessageDeletion(message, deletesAllVersions: allVersions)
        case .codeDisclosure(_, let change, _):
            change.state.commit(request.id)
        }
    }

    private func performMessageDeletion(
        _ message: ChatMessage,
        deletesAllVersions: Bool
    ) {
        if deletesAllVersions {
            model.deleteAllMessageVersions(message.id)
        } else {
            model.deleteMessage(message.id)
        }
    }

    private func messageReplacementLandingWasInterrupted(
        _ scrollView: UIScrollView,
        expectedScrollViewIdentity: ObjectIdentifier,
        allowsInitiatingControlTap: Bool = false
    ) -> Bool {
        let admitsControlTap = allowsInitiatingControlTap && isUnarmedNativeControlTap(scrollView)
        return ObjectIdentifier(scrollView) != expectedScrollViewIdentity
            || (!admitsControlTap && nativeScrollHasActiveTouch(scrollView))
            || (!admitsControlTap && scrollView.isTracking)
            || scrollView.isDragging
            || scrollView.isDecelerating
            || isNativeScrollAnimating(scrollView)
            || isVerticalScrollGestureActive
            || isNativeVerticalScrollMotionArmed
    }

    private func prepareForMessageReplacementLanding() {
        cancelAutomaticReasoningCollapseOwner(reason: "messageReplacement")
        invalidateVersionReplacement(reason: "messageReplacement")
        streamingTailRecoveryTask?.cancel()
        streamingTailRecoveryTask = nil
        autoFollowEngaged = false
    }

    private func applyMessageReplacementLandingCorrection(
        targetMessageID: UUID,
        desiredMinY: CGFloat,
        anchorID: ConversationBottomAnchorID,
        expectedScrollViewIdentity: ObjectIdentifier
    ) -> Bool {
        guard currentConversationBottomAnchorID == anchorID,
              let targetFrame = validConcreteMessageFrame(
                targetMessageID,
                anchorID: anchorID
              ),
              let scrollView = chatScrollViewBox.scrollView,
              scrollView.window != nil,
              scrollView.bounds.height > 0,
              scrollView.contentOffset.y.isFinite,
              scrollView.contentSize.height.isFinite,
              !messageReplacementLandingWasInterrupted(
                scrollView,
                expectedScrollViewIdentity: expectedScrollViewIdentity
              ) else { return false }

        let minimumOffsetY = -scrollView.adjustedContentInset.top
        let maximumOffsetY = max(
            minimumOffsetY,
            scrollView.contentSize.height
                - scrollView.bounds.height
                + scrollView.adjustedContentInset.bottom
        )
        let requestedOffsetY = scrollView.contentOffset.y
            + targetFrame.minY
            - desiredMinY
        let correctedOffsetY = min(
            max(requestedOffsetY, minimumOffsetY),
            maximumOffsetY
        )
        guard correctedOffsetY.isFinite else { return false }

        if abs(correctedOffsetY - scrollView.contentOffset.y) > 0.75 {
            traceScrollCommand(
                source: "messageReplacement.correctTarget",
                target: "messageHost:\(ChatBottomTrace.shortID(targetMessageID))",
                animation: "disabled"
            )
            UIView.performWithoutAnimation {
                scrollView.setContentOffset(
                    CGPoint(
                        x: scrollView.contentOffset.x,
                        y: correctedOffsetY
                    ),
                    animated: false
                )
            }
        }
        return true
    }

    private func finishMessageReplacementAutoFollow(
        sourceWasAutoFollowEngaged: Bool,
        sourceWasAtBottom: Bool
    ) {
        let bottomState = refreshMeasuredBottomStateFromUIKit()
        lastKnownNearBottom = bottomState.isNearBottom
        lastMeasuredNearBottom = bottomState.isNearBottom
        lastMeasuredAtBottom = bottomState.isAtBottom
        autoFollowEngaged = sourceWasAutoFollowEngaged
            && sourceWasAtBottom
            && bottomState.isAtBottom
            && allowsConversationAutoFollow
            && !model.hasLaterMessages
            && hasCurrentConcreteLatestBottomContent
    }

    private func deleteMessagePreservingReadingPosition(
        _ message: ChatMessage,
        deletesAllVersions: Bool
    ) {
        cancelMessageReplacementLanding()
        guard message.conversationID == model.selectedConversationID,
              !model.isConversationStreaming(message.conversationID),
              let scrollView = chatScrollViewBox.scrollView,
              scrollView.window != nil,
              !messageReplacementLandingWasInterrupted(
                  scrollView,
                  expectedScrollViewIdentity: ObjectIdentifier(scrollView)
              ) else {
            performMessageDeletion(message, deletesAllVersions: deletesAllVersions)
            return
        }

        let sourceAnchorID = currentConversationBottomAnchorID
        let atBottom = currentUIKitBottomState?.isAtBottom == true
        let deletingLatestAtBottom = atBottom && !model.hasLaterMessages
            && sourceAnchorID.messageIDs.last == message.id
        let precedingUserID = deletingLatestAtBottom ? nil : deletionLandingTargetID(for: message)
        // Prefer the old user-row semantics if it is actually visible. Otherwise
        // keep a surviving visible row; a full-screen deleted row needs an ID
        // landing instead of waiting for an offscreen user to produce a frame.
        let readableTop = scrollView.adjustedContentInset.top + topContentSpacerHeight
        let readableBottom = scrollView.bounds.height - composerBottomClearance
        let frames = messageFrames
        func isReadable(_ id: UUID) -> Bool {
            guard id != message.id, let frame = frames[id],
                  frame.maxY > readableTop, frame.minY < readableBottom else { return false }
            return validConcreteMessageFrame(id, anchorID: sourceAnchorID) != nil
        }
        let readingAnchorID: UUID?
        if deletingLatestAtBottom {
            readingAnchorID = nil
        } else {
            readingAnchorID = precedingUserID.flatMap { isReadable($0) ? $0 : nil }
                ?? sourceAnchorID.messageIDs.first(where: isReadable)
        }
        var request = MessageReplacementViewportRequest(
            id: UUID(),
            edit: .deletion(message, allVersions: deletesAllVersions),
            sourceAnchorID: sourceAnchorID,
            scrollViewIdentity: ObjectIdentifier(scrollView),
            readingAnchorID: readingAnchorID,
            readingAnchorMinY: readingAnchorID.flatMap { frames[$0]?.minY },
            precedingUserID: precedingUserID,
            sourceWasAutoFollowEngaged: autoFollowEngaged,
            sourceWasAtBottom: atBottom
        )
        // Removing the last row can expose an older version or the preceding
        // message. Its height may only become known during native self-sizing.
        request.keepsExactBottom = deletingLatestAtBottom
        if !deletesAllVersions, !request.keepsExactBottom, readingAnchorID == nil,
           let frame = validConcreteMessageFrame(message.id, anchorID: sourceAnchorID) {
            let insets = scrollView.adjustedContentInset
            let viewport = scrollView.bounds.height - insets.top - insets.bottom
            if frame.height > viewport, viewport > 0 {
                // Invert UIKit's row alignment before replacing a screen-filling
                // version. The same fractional anchor works at the new height.
                request.deletionReadingFraction = min(1, max(0, (insets.top - frame.minY) / (frame.height - viewport)))
            }
        }
        prepareForMessageReplacementLanding()
        messageReplacementRequest = request
        ChatBottomTrace.log(
            "MESSAGE_REPLACEMENT_BEGIN request=\(ChatBottomTrace.shortID(request.id))"
                + " deleted=\(ChatBottomTrace.shortID(message.id))"
                + " visibleAnchor=\(readingAnchorID.map(ChatBottomTrace.shortID) ?? "nil") "
                + chatBottomTraceState
        )
    }

    private func commitMessageReplacementAfterRelease(
        _ requestID: UUID,
        sourceAnchorID: ConversationBottomAnchorID,
        using scrollProxy: ChatTranscriptProxy
    ) {
        guard var request = messageReplacementRequest,
              request.id == requestID,
              !request.didCommit else { return }
        guard sourceAnchorID == request.sourceAnchorID,
              currentConversationBottomAnchorID == sourceAnchorID,
              let scrollView = chatScrollViewBox.scrollView,
              !messageReplacementLandingWasInterrupted(
                  scrollView, expectedScrollViewIdentity: request.scrollViewIdentity
              ) else {
            cancelMessageReplacementLanding()
            return
        }
        if let change = request.codeDisclosure {
            let anchor: NativeChatRowResizeAnchor = request.keepsExactBottom
                ? .transcriptBottom : change.edge == .header ? .top : .bottom
            // Install the native sizing owner before observable disclosure
            // state changes. Child layout can precede the outer view update.
            guard nativeTranscriptDriver.beginRowResize(
                requestID: request.id, rowID: request.message.id, anchor: anchor
            ) else { cancelMessageReplacementLanding(); return }
        }
        // Mark committed before touching the model: a cancellation can discard
        // viewport work, but must never repeat or lose the explicit deletion.
        request.didCommit = true
        messageReplacementRequest = request
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            performMessageViewportEdit(request)
            if let replacement = request.replacementMessage {
                request.targetMessageID = currentConversationBottomAnchorID.messageIDs.contains(replacement.id) ? replacement.id : nil
            } else if request.codeDisclosure != nil {
                request.targetMessageID = request.message.id
            } else if request.keepsExactBottom {
                request.targetMessageID = currentConversationBottomAnchorID.messageIDs.last
            } else if request.deletionReadingFraction != nil,
                      let sibling = model.messages.first(where: {
                          $0.id != request.message.id && $0.versionGroupKey == request.message.versionGroupKey
                      }) {
                request.targetMessageID = sibling.id
            } else {
                request.deletionReadingFraction = nil
                request.targetMessageID = MessageDeletionLandingPolicy.targetID(
                deletedID: request.message.id,
                readingAnchorID: request.readingAnchorID,
                precedingUserID: request.precedingUserID,
                sourceIDs: sourceAnchorID.messageIDs,
                survivingIDs: currentConversationBottomAnchorID.messageIDs
                )
            }
            messageReplacementLayoutSessionID = currentChatViewportSessionID
            request.landingAnchorID = currentConversationBottomAnchorID
            // UIKit applies the replacement destination with the row update.
            // Root only acknowledges measured completion; it never reveals the
            // new row's top or performs a second offset correction.
            request.didIssueLanding = request.usesNativeLanding
            messageReplacementRequest = request
        }
        guard request.targetMessageID != nil else {
            request.codeDisclosure?.state.finish(request.id)
            messageReplacementRequest = nil
            releaseCodeDisclosureDisplay(request)
            return
        }
        ChatBottomTrace.log(
            "MESSAGE_REPLACEMENT_WINDOW request=\(ChatBottomTrace.shortID(requestID))"
                + " rows=\(currentConversationBottomAnchorID.messageIDs.count) "
                + chatBottomTraceState
        )
        guard !request.usesNativeLanding else { return }
        // One initial opportunity after the view update. Subsequent progress is
        // driven by actual row/bottom geometry callbacks, never by a retry loop.
        messageReplacementLandingTask = Task { @MainActor in
            await awaitNextMainQueueTurn()
            guard !Task.isCancelled,
                  messageReplacementRequest?.id == requestID else { return }
            messageReplacementLandingTask = nil
            advanceMessageReplacementIfReady(using: scrollProxy)
        }
    }

    private func messageReplacementLayoutWaitReason(
        _ request: MessageReplacementViewportRequest
    ) -> String? {
        guard let anchorID = request.landingAnchorID,
              anchorID == currentConversationBottomAnchorID,
              messageReplacementLayoutSessionID == currentChatViewportSessionID else {
            return "windowNotCurrent"
        }
        guard let targetID = request.targetMessageID,
              validConcreteMessageFrame(targetID, anchorID: anchorID) != nil else {
            return "targetFrameMissing"
        }
        if let change = request.codeDisclosure {
            guard let codeSize = request.codeLayoutSize,
                  change.state.layoutRequestID == request.id else { return "codeLayoutPending" }
            guard messageFramesLayoutRequestID == request.id else { return "messageLayoutPending" }
            guard let scrollView = chatScrollViewBox.scrollView,
                  let codeFrame = change.state.anchor.frameInWindow(matching: scrollView),
                  abs(codeFrame.width - codeSize.width) <= 2,
                  abs(codeFrame.height - codeSize.height) <= 2 else {
                return "codeAnchorPending"
            }
        }
        guard let bottom = latestConversationBottomAnchorFrame,
              bottom.anchorID == anchorID else { return "bottomFrameMissing" }
        if request.codeDisclosure != nil, bottom.layoutRequestID != request.id {
            return "bottomLayoutPending"
        }
        guard let scrollView = chatScrollViewBox.scrollView,
              scrollView.window != nil else { return "scrollViewMissing" }
        guard !messageReplacementLandingWasInterrupted(
            scrollView, expectedScrollViewIdentity: request.scrollViewIdentity
        ) else { return "scrollInterrupted" }
        guard let geometry = currentNativeLandingGeometry(anchorID: anchorID) else {
            return "nativeLayoutPending"
        }
        // Use the layout's actual minimum, including its current safe-area
        // insets, rather than calculating a second minimum in the outer view.
        let measuredContentEnd = max(
            bottom.frame.maxY + scrollView.contentOffset.y,
            geometry.minimumContentHeight
        )
        guard measuredContentEnd.isFinite, scrollView.contentSize.height.isFinite,
              scrollView.bounds.height > 0 else { return "geometryInvalid" }
        guard abs(measuredContentEnd - scrollView.contentSize.height) <= 2 else {
            return "geometryMismatch"
        }
        return nil
    }

    private func messageReplacementDesiredMinY(_ request: MessageReplacementViewportRequest) -> CGFloat? {
        guard request.usesNativeLanding,
              let anchorID = request.landingAnchorID,
              let targetID = request.targetMessageID,
              let frame = validConcreteMessageFrame(targetID, anchorID: anchorID),
              let scrollView = chatScrollViewBox.scrollView else { return nil }
        if request.keepsExactBottom {
            let maximumOffset = max(-scrollView.adjustedContentInset.top,
                scrollView.contentSize.height - scrollView.bounds.height + scrollView.adjustedContentInset.bottom)
            return frame.minY + scrollView.contentOffset.y - maximumOffset
        }
        if let fraction = request.deletionReadingFraction {
            let insets = scrollView.adjustedContentInset
            let viewport = scrollView.bounds.height - insets.top - insets.bottom
            return insets.top + (viewport - frame.height) * fraction
        }
        if case .codeDisclosure(_, let change, let sourceEdgeY) = request.edit {
            guard let codeFrame = change.state.anchor.frameInWindow(matching: scrollView) else { return nil }
            return frame.minY + sourceEdgeY - change.edge.position(in: codeFrame)
        }
        return request.readingAnchorMaxY.map {
            min($0, max(1, nativeViewportHeight - composerBottomClearance)) - frame.height
        }
    }

    private func revealMessageReplacementTargetIfNeeded(
        _ request: MessageReplacementViewportRequest,
        using scrollProxy: ChatTranscriptProxy
    ) {
        guard messageReplacementLandingTask == nil,
              messageReplacementRequest?.id == request.id,
              !request.didRequestTargetReveal,
              request.didCommit, !request.didIssueLanding,
              let anchorID = request.landingAnchorID,
              anchorID == currentConversationBottomAnchorID,
              messageReplacementLayoutSessionID == currentChatViewportSessionID,
              let targetID = request.targetMessageID,
              anchorID.messageIDs.contains(targetID),
              let geometry = nativeTranscriptDriver.latestGeometry,
              geometry.publicationID == AnyHashable(NativeChatPublicationID(
                anchorID: anchorID,
                layoutRequestID: activeCodeLayoutRequestID
              )),
              geometry.containerSize.width > 0,
              geometry.containerSize.height > 0,
              let scrollView = chatScrollViewBox.scrollView,
              scrollView === nativeTranscriptDriver.scrollView,
              scrollView.window != nil,
              !hasConcreteNativeUserScrollOwnership,
              !model.isDrawerPresented,
              !messageReplacementLandingWasInterrupted(
                scrollView, expectedScrollViewIdentity: request.scrollViewIdentity
              ) else { return }
        // Set before dispatching: synchronous geometry and the later preference
        // ACK must not turn this one reveal into a retrying position writer.
        messageReplacementRequest?.didRequestTargetReveal = true
        messageReplacementLandingTask = Task { @MainActor in
            let completed = await scrollProxy.animate(
                conversationMessageHostID(for: targetID), anchor: .top,
                duration: 0, timing: .smooth
            )
            guard !Task.isCancelled,
                  messageReplacementRequest?.id == request.id else { return }
            guard completed,
                  currentConversationBottomAnchorID == anchorID,
                  messageReplacementLayoutSessionID == currentChatViewportSessionID,
                  chatScrollViewBox.scrollView === scrollView,
                  scrollView === nativeTranscriptDriver.scrollView,
                  !hasConcreteNativeUserScrollOwnership,
                  !model.isDrawerPresented,
                  !messageReplacementLandingWasInterrupted(
                    scrollView, expectedScrollViewIdentity: request.scrollViewIdentity
                  ) else {
                cancelMessageReplacementLanding()
                return
            }
            messageReplacementLandingTask = nil
            // Completion proves the actual native target was measured. Root's
            // exact current preference may arrive later; keep that existing
            // layout guard and let its event finish the correction once ready.
            advanceMessageReplacementIfReady(using: scrollProxy)
            finishMessageReplacementIfReady()
        }
    }

    private func advanceMessageReplacementIfReady(using scrollProxy: ChatTranscriptProxy) {
        guard messageReplacementLandingTask == nil,
              let request = messageReplacementRequest,
              request.didCommit, !request.didIssueLanding,
              let anchorID = request.landingAnchorID,
              let targetID = request.targetMessageID else { return }
        if let reason = messageReplacementLayoutWaitReason(request) {
            if messageReplacementRequest?.layoutWaitReason != reason {
                messageReplacementRequest?.layoutWaitReason = reason
                ChatBottomTrace.log(
                    "MESSAGE_REPLACEMENT_WAIT request=\(ChatBottomTrace.shortID(request.id))"
                        + " reason=\(reason) " + chatBottomTraceState
                )
            }
            if reason == "targetFrameMissing" {
                revealMessageReplacementTargetIfNeeded(request, using: scrollProxy)
            }
            return
        }
        messageReplacementRequest?.didIssueLanding = true
        messageReplacementLandingTask?.cancel()
        ChatBottomTrace.log(
            "MESSAGE_REPLACEMENT_LAYOUT_READY request=\(ChatBottomTrace.shortID(request.id)) "
                + chatBottomTraceState
        )
        var needsNativeLanding = false
        let desiredMinY = messageReplacementDesiredMinY(request)
        if let desiredMinY,
           applyMessageReplacementLandingCorrection(targetMessageID: targetID, desiredMinY: desiredMinY,
                anchorID: anchorID, expectedScrollViewIdentity: request.scrollViewIdentity) {
            // Preserve the requested code/reply edge or the exact bottom.
        } else if request.readingAnchorID == targetID,
           let desiredMinY = request.readingAnchorMinY,
           applyMessageReplacementLandingCorrection(
               targetMessageID: targetID,
               desiredMinY: desiredMinY,
               anchorID: anchorID,
               expectedScrollViewIdentity: request.scrollViewIdentity
           ) {
            // Keep the reader's visible row in the same screen position.
        } else if !request.didRequestTargetReveal {
            traceScrollCommand(
                source: "messageReplacement.realRow",
                target: "messageHost:\(ChatBottomTrace.shortID(targetID))",
                animation: "disabled"
            )
            needsNativeLanding = true
        }
        let requiresNativeCommand = needsNativeLanding
        messageReplacementLandingTask = Task { @MainActor in
            if requiresNativeCommand {
                let completed = await scrollProxy.animate(
                    conversationMessageHostID(for: targetID), anchor: .top,
                    duration: 0, timing: .smooth
                )
                guard completed else {
                    if messageReplacementRequest?.id == request.id {
                        cancelMessageReplacementLanding()
                    }
                    return
                }
            }
            await awaitNextMainQueueTurn()
            guard !Task.isCancelled,
                  messageReplacementRequest?.id == request.id else { return }
            messageReplacementLandingTask = nil
            finishMessageReplacementIfReady()
        }
    }

    private func finishMessageReplacementIfReady() {
        guard let request = messageReplacementRequest,
              request.didCommit, request.didIssueLanding,
              messageReplacementLayoutWaitReason(request) == nil,
              let anchorID = request.landingAnchorID,
              anchorID == currentConversationBottomAnchorID,
              let targetID = request.targetMessageID,
              let frame = validConcreteMessageFrame(targetID, anchorID: anchorID),
              let scrollView = chatScrollViewBox.scrollView,
              frame.maxY > 0, frame.minY < max(0, scrollView.bounds.height - composerBottomClearance),
              !messageReplacementLandingWasInterrupted(
                  scrollView, expectedScrollViewIdentity: request.scrollViewIdentity
              ) else { return }
        if let desiredMinY = messageReplacementDesiredMinY(request) {
            let minimumOffset = -scrollView.adjustedContentInset.top
            let maximumOffset = max(minimumOffset,
                scrollView.contentSize.height - scrollView.bounds.height + scrollView.adjustedContentInset.bottom)
            let expectedOffset = min(max(scrollView.contentOffset.y + frame.minY - desiredMinY,
                minimumOffset), maximumOffset)
            guard expectedOffset.isFinite, abs(scrollView.contentOffset.y - expectedOffset) <= 2 else { return }
        }
        MessageTextViewportDrawing.refreshAfterLayout(in: scrollView)
        request.codeDisclosure?.state.finish(request.id, didLand: true)
        nativeTranscriptDriver.endRowResize(request.id)
        messageReplacementRequest = nil
        messageReplacementLandingTask?.cancel()
        messageReplacementLandingTask = nil
        finishMessageReplacementAutoFollow(
            sourceWasAutoFollowEngaged: request.sourceWasAutoFollowEngaged,
            sourceWasAtBottom: request.sourceWasAtBottom
        )
        // Rejoin bottom following before publishing the buffered stream. The
        // visual feedback does not hold this lease or delay new text.
        releaseCodeDisclosureDisplay(request)
        ChatBottomTrace.log(
            "MESSAGE_REPLACEMENT_LANDED request=\(ChatBottomTrace.shortID(request.id))"
                + " target=\(ChatBottomTrace.shortID(targetID)) mode=realRow "
                + chatBottomTraceState
        )
    }

    private func cancelMessageReplacementLanding() {
        let pending = messageReplacementRequest
        messageReplacementRequest = nil
        messageReplacementLandingTask?.cancel()
        messageReplacementLandingTask = nil
        if let pending {
            nativeTranscriptDriver.endRowResize(pending.id)
            var transaction = Transaction()
            transaction.disablesAnimations = true
            withTransaction(transaction) {
                // Persist explicit model edits even if their positioning is
                // interrupted. An uncommitted display-only fold can yield to
                // the user's drag without committing its requested height change.
                if !pending.didCommit, pending.codeDisclosure == nil {
                    performMessageViewportEdit(pending)
                }
                pending.codeDisclosure?.state.finish(pending.id)
            }
            releaseCodeDisclosureDisplay(pending)
        }
    }

    private func scheduleUserScrollIdleReset() {
        userScrollIdleTask?.cancel()
        let delay = model.preferences.autoScrollIdleSeconds
        userScrollIdleTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled else { return }
            // Refresh from the current UIScrollView before deciding whether the reader
            // returned to the exact bottom during the idle interval.
            let bottomState = refreshMeasuredBottomStateFromUIKit()
            lastKnownNearBottom = bottomState.isNearBottom
            isUserScrollActive = false
            // 和旧 Kelivo 一致：离开底部后仍保持脱钩，绝不在计时结束时抢滚动。
            autoFollowEngaged = allowsConversationAutoFollow
                && bottomState.isAtBottom
                && !model.hasLaterMessages
                && hasCurrentConcreteLatestBottomContent
        }
    }

    private func cancelUserMessageSendPositioning(
        consumingPendingRequest: Bool
    ) {
        let hadActiveTask = userMessageSendPositionTask != nil
            || activeUserMessageSendPositionRequestID != nil
        userMessageSendPositionTask?.cancel()
        userMessageSendPositionTask = nil
        activeUserMessageSendPositionRequestID = nil
        activeUserMessageSendPositionTaskID = nil
        clearSendPositionNativeRelease()
        keyboardUnifiedSendHandoff = nil
        if consumingPendingRequest,
           let request = model.pendingUserMessageSendPositionRequest,
           request.conversationID == model.selectedConversationID {
            model.consumeUserMessageSendPositionRequest(request.id)
        }
        if hadActiveTask {
            ChatBottomTrace.log(
                "SEND_POSITION_CANCEL consume=\(consumingPendingRequest) "
                    + chatBottomTraceState
            )
        }
    }

    private func clearUserMessageSendPositioningTask(
        for requestID: UUID,
        taskID: UUID
    ) {
        guard activeUserMessageSendPositionRequestID == requestID,
              activeUserMessageSendPositionTaskID == taskID else { return }
        userMessageSendPositionTask = nil
        activeUserMessageSendPositionRequestID = nil
        activeUserMessageSendPositionTaskID = nil
        clearSendPositionNativeRelease(for: requestID)
        if keyboardUnifiedSendHandoff?.requestID == requestID {
            keyboardUnifiedSendHandoff = nil
        }
    }

    private func clearSendPositionNativeRelease(for requestID: UUID? = nil) {
        if requestID == nil
            || sendPositionNativeReleaseRequest?.requestID == requestID {
            sendPositionNativeReleaseRequest = nil
        }
        if requestID == nil
            || acknowledgedSendPositionNativeRelease?.requestID == requestID {
            acknowledgedSendPositionNativeRelease = nil
        }
    }

    private func abandonUserMessageSendPositioningTask(
        _ request: UserMessageSendPositionRequest,
        taskID: UUID
    ) {
        guard activeUserMessageSendPositionRequestID == request.id,
              activeUserMessageSendPositionTaskID == taskID else { return }
        if model.releaseSendPresentationGate(request.id) {
            ChatBottomTrace.log(
                "SEND_PRESENTATION_RELEASE reason=positionTaskAbandoned"
                    + " request=\(ChatBottomTrace.shortID(request.id)) "
                    + chatBottomTraceState
            )
        }
        clearUserMessageSendPositioningTask(for: request.id, taskID: taskID)
        model.consumeUserMessageSendPositionRequest(request.id)
    }

    private func isCurrentUserMessageSendPositionRequest(
        _ request: UserMessageSendPositionRequest,
        taskID: UUID
    ) -> Bool {
        activeUserMessageSendPositionRequestID == request.id
            && activeUserMessageSendPositionTaskID == taskID
            && model.pendingUserMessageSendPositionRequest == request
            && model.selectedConversationID == request.conversationID
            && model.messages.contains(where: { $0.id == request.messageID })
            && !model.isDrawerPresented
    }

    private func beginKeyboardUnifiedSendHandoff(requestID: UUID) {
        guard isComposerKeyboardPresented,
              // Publishing the canonical reply changes the transcript anchor.
              // Keep its reservation stable until the keyboard viewport owner
              // finishes; the existing send task then owns presentation release.
              !nativeTranscriptDriver.externalViewportMotion,
              sendPositionNativeReleaseRequest == nil,
              activeUserMessageSendPositionRequestID == nil,
              let request = model.pendingUserMessageSendPositionRequest,
              request.id == requestID,
              let gate = model.sendPresentationGate,
              gate.requestID == requestID,
              gate.conversationID == request.conversationID,
              gate.userMessageID == request.messageID,
              isSendPresentationUserFrameReady(request),
              let userFrame = validConcreteMessageFrame(
                request.messageID,
                anchorID: currentConversationBottomAnchorID
              ),
              userFrame.maxY > 0,
              userFrame.minY < nativeViewportHeight,
              let scrollView = chatScrollViewBox.scrollView,
              scrollView.window != nil,
              !nativeScrollHasActiveTouch(scrollView),
              !scrollView.isTracking,
              !scrollView.isDragging,
              !scrollView.isDecelerating,
              !isNativeScrollAnimating(scrollView) else { return }

        let handoff = KeyboardUnifiedSendHandoff(
            requestID: requestID,
            conversationID: gate.conversationID,
            userMessageID: gate.userMessageID,
            assistantMessageID: gate.assistantMessageID
        )
        keyboardUnifiedSendHandoff = handoff
        guard model.releaseSendPresentationGate(requestID) else {
            keyboardUnifiedSendHandoff = nil
            return
        }
        ChatBottomTrace.log(
            "SEND_PRESENTATION_RELEASE reason=keyboardUnifiedTrajectory"
                + " request=\(ChatBottomTrace.shortID(requestID))"
                + " user=\(ChatBottomTrace.shortID(handoff.userMessageID))"
                + " assistant=\(ChatBottomTrace.shortID(handoff.assistantMessageID)) "
                + chatBottomTraceState
        )
    }

    private func isSendPresentationUserFrameReady(
        _ request: UserMessageSendPositionRequest
    ) -> Bool {
        guard let gate = model.sendPresentationGate,
              gate.requestID == request.id,
              gate.conversationID == request.conversationID,
              gate.userMessageID == request.messageID else { return false }
        let anchorID = currentConversationBottomAnchorID
        guard anchorID.messageIDs.last == request.messageID,
              !anchorID.messageIDs.contains(gate.assistantMessageID),
              messageFramesAnchorID == anchorID,
              let frame = messageFrames[request.messageID],
              frame.minX.isFinite,
              frame.minY.isFinite,
              frame.width.isFinite,
              frame.height.isFinite,
              frame.width > 0,
              frame.height > 0,
              nativeViewportHeight > 0,
              frame.maxY > 0,
              frame.minY < nativeViewportHeight else { return false }
        return true
    }

    private func awaitSendPresentationUserFrame(
        _ request: UserMessageSendPositionRequest,
        taskID: UUID,
        observesInitialPlacement: Bool
    ) async -> Bool {
        // SwiftUI's logical completion can precede the real UIScrollView idle
        // phase of the already-issued 0.32-second placement. Direct
        // keyboard-cleared sends therefore receive the same bounded physical
        // observation budget as the established off-bottom handoff. A
        // keyboard-unified fallback keeps its existing budget. This observer
        // never issues a scroll command; it only waits for physical idle and
        // the exact request/revision row ACK.
        let maximumAttempts = observesInitialPlacement ? 28 : 10
        var previousStableFrame: CGRect?
        var consecutiveStableSamples = 0
        for attempt in 0..<maximumAttempts {
            guard isCurrentUserMessageSendPositionRequest(
                request,
                taskID: taskID
            ) else { return false }
            let anchorID = currentConversationBottomAnchorID
            let currentFrame = validConcreteMessageFrame(
                request.messageID,
                anchorID: anchorID
            )
            let scrollView = chatScrollViewBox.scrollView
            let isPhysicallyIdle = scrollView?.window != nil
                && !nativeScrollHasActiveTouch(scrollView)
                && !(scrollView?.isTracking ?? false)
                && !(scrollView?.isDragging ?? false)
                && !(scrollView?.isDecelerating ?? false)
                && !isNativeScrollAnimating(scrollView)
            if isSendPresentationUserFrameReady(request),
               isPhysicallyIdle,
               let currentFrame {
                if let previousStableFrame,
                   abs(previousStableFrame.minY - currentFrame.minY) <= 1,
                   abs(previousStableFrame.maxY - currentFrame.maxY) <= 1 {
                    consecutiveStableSamples += 1
                } else {
                    consecutiveStableSamples = 1
                }
                previousStableFrame = currentFrame
                if consecutiveStableSamples >= 2 {
                    return true
                }
            } else {
                previousStableFrame = nil
                consecutiveStableSamples = 0
            }
            await awaitNextMainQueueTurn()
            if attempt + 1 < maximumAttempts {
                try? await Task.sleep(for: .milliseconds(16))
            }
        }
        return false
    }

    private func isKeyboardUnifiedSendTailReady(
        _ request: UserMessageSendPositionRequest,
        handoff: KeyboardUnifiedSendHandoff
    ) -> Bool {
        guard handoff.requestID == request.id,
              handoff.conversationID == request.conversationID,
              handoff.userMessageID == request.messageID,
              model.pendingUserMessageSendPositionRequest == request,
              model.selectedConversationID == request.conversationID,
              !model.isDrawerPresented else { return false }
        let anchorID = currentConversationBottomAnchorID
        guard !model.hasLaterMessages,
              anchorID.messageIDs.count >= 2,
              Array(anchorID.messageIDs.suffix(2))
                == [handoff.userMessageID, handoff.assistantMessageID],
              let geometry = currentNativeLandingGeometry(anchorID: anchorID) else { return false }
        return hasNativeConcreteBottomLanding(geometry, tailMessageID: handoff.assistantMessageID)
    }

    @discardableResult
    private func finishKeyboardUnifiedSendHandoffIfReady(
        _ request: UserMessageSendPositionRequest
    ) -> Bool {
        // Once fallback has taken this request, only its physical animation
        // completion may consume it. Geometry can already report the target
        // offset while that animation is still moving on screen.
        guard activeUserMessageSendPositionRequestID != request.id,
              let handoff = keyboardUnifiedSendHandoff,
              isKeyboardUnifiedSendTailReady(request, handoff: handoff) else {
            return false
        }

        pendingKeyboardViewportPin = nil
        cancelKeyboardNativeSettleWatcher()
        invalidateKeyboardDismissalTransition()
        userScrollIdleTask?.cancel()
        userScrollIdleTask = nil
        streamingTailRecoveryTask?.cancel()
        streamingTailRecoveryTask = nil
        isUserScrollActive = false
        lastKnownNearBottom = true
        lastMeasuredNearBottom = true
        lastMeasuredAtBottom = true
        autoFollowEngaged = allowsConversationAutoFollow
        keyboardBottomFollowIntent = false
        if allowsConversationAutoFollow {
            nativeSendExactBottomHandoffRequest &+= 1
        }
        keyboardUnifiedSendHandoff = nil
        model.consumeUserMessageSendPositionRequest(request.id)
        ChatBottomTrace.log(
            "SEND_POSITION_FINISH exact=true source=keyboardUnifiedTrajectory"
                + " request=\(ChatBottomTrace.shortID(request.id))"
                + " user=\(ChatBottomTrace.shortID(handoff.userMessageID))"
                + " assistant=\(ChatBottomTrace.shortID(handoff.assistantMessageID)) "
                + chatBottomTraceState
        )
        return true
    }

    private func animateInitialSendPlacement(
        to userHostID: ConversationMessageHostID,
        using scrollProxy: ChatTranscriptProxy
    ) async -> Bool {
        await scrollProxy.animate(userHostID, anchor: UnitPoint(x: 0.5, y: 0.68),
                                  duration: chatSendPlacementDuration, timing: .easeOut)
    }

    private func animateOffBottomSendPlacement<Target: Hashable>(
        to targetID: Target,
        using scrollProxy: ChatTranscriptProxy,
        anchor: UnitPoint = UnitPoint(x: 0.5, y: 0.68)
    ) async -> Bool {
        await scrollProxy.animate(targetID, anchor: anchor,
                                  duration: chatSendPlacementDuration, timing: .send)
    }

    private func awaitConcreteOffBottomUserLanding(
        _ request: UserMessageSendPositionRequest,
        taskID: UUID
    ) async -> Bool {
        let landingAnchorID = currentConversationBottomAnchorID
        guard landingAnchorID.messageIDs.last == request.messageID else {
            return false
        }
        // ScrollProxy's animation completion can precede UIScrollView's real
        // idle phase. Observe the existing 0.32-second move without issuing a
        // second target; only the concrete user tail at the strict bottom can
        // hand the next growing revision to ordinary native follow.
        for attempt in 0..<28 {
            if isConcreteSendBottomLanding(
                request,
                taskID: taskID,
                anchorID: landingAnchorID,
                tailMessageID: request.messageID
            ) {
                return true
            }
            guard isCurrentUserMessageSendPositionRequest(
                request,
                taskID: taskID
            ), currentConversationBottomAnchorID == landingAnchorID,
               landingAnchorID.messageIDs.last == request.messageID,
               !hasConcreteNativeUserScrollOwnership,
               !isUserDrivenNativeScrollMotionInFlight else {
                return false
            }
            await awaitNextMainQueueTurn()
            if attempt < 27 {
                try? await Task.sleep(for: .milliseconds(16))
            }
        }
        return isConcreteSendBottomLanding(
            request,
            taskID: taskID,
            anchorID: landingAnchorID,
            tailMessageID: request.messageID
        )
    }

    private func finishUserMessageSendPositioning(
        _ request: UserMessageSendPositionRequest,
        taskID: UUID,
        reachedExactBottom: Bool,
        landingAnchorID: ConversationBottomAnchorID?,
        tailMessageID: UUID?,
        preauthorizedExactConcreteHandoff: Bool = false
    ) {
        guard activeUserMessageSendPositionRequestID == request.id,
              activeUserMessageSendPositionTaskID == taskID else { return }
        let liveBottomState = currentUIKitBottomState
        let hasUserDrivenMotion = isUserDrivenNativeScrollMotionInFlight
        let hasExactConcreteHandoff: Bool
        let hasShortContentTopHandoff: Bool
        if let landingAnchorID, let tailMessageID {
            hasExactConcreteHandoff = preauthorizedExactConcreteHandoff
                || (reachedExactBottom
                    && isConcreteSendBottomLanding(
                        request,
                        taskID: taskID,
                        anchorID: landingAnchorID,
                        tailMessageID: tailMessageID
                    ))
            hasShortContentTopHandoff = isConcreteShortContentSendLanding(
                request,
                taskID: taskID,
                anchorID: landingAnchorID,
                tailMessageID: tailMessageID,
                liveBottomState: liveBottomState,
                hasUserDrivenMotion: hasUserDrivenMotion
            )
        } else {
            hasExactConcreteHandoff = preauthorizedExactConcreteHandoff
            hasShortContentTopHandoff = false
        }
        let reachedAuthorizedBottom = hasExactConcreteHandoff
            || hasShortContentTopHandoff
        let liveBottomDescription = liveBottomState.map {
            String($0.isAtBottom)
        } ?? "nil"
        ChatBottomTrace.log(
            "SEND_POSITION_FINISH exact=\(reachedAuthorizedBottom)"
                + " taskExact=\(reachedExactBottom)"
                + " uikitExact=\(liveBottomDescription)"
                + " concreteHandoff=\(hasExactConcreteHandoff)"
                + " preauthorizedHandoff=\(preauthorizedExactConcreteHandoff)"
                + " shortContentHandoff=\(hasShortContentTopHandoff)"
                + " userMotion=\(hasUserDrivenMotion)"
                + " message=\(ChatBottomTrace.shortID(request.messageID)) "
                + chatBottomTraceState
        )
        clearUserMessageSendPositioningTask(for: request.id, taskID: taskID)
        model.consumeUserMessageSendPositionRequest(request.id)

        if reachedAuthorizedBottom {
            isUserScrollActive = false
            lastKnownNearBottom = true
            lastMeasuredNearBottom = true
            lastMeasuredAtBottom = hasExactConcreteHandoff
            // The ordinary 4742 path explicitly released ScrollPosition before
            // proxy placement. Do not consume the native re-arm generation
            // here: the ensuing shouldPin transition must rebuild `.bottom`
            // semantics for streaming growth. The keyboard-unified path uses
            // its separate token to re-arm the native edge without scrolling.
            autoFollowEngaged = allowsConversationAutoFollow
            keyboardBottomFollowIntent = model.isComposerFocused
        } else {
            // A concrete message remains visible, but no synthetic bottom fact
            // is invented. The reader can explicitly choose bottom navigation
            // if the bounded handoff was interrupted by layout churn.
            isUserScrollActive = true
            lastKnownNearBottom = liveBottomState?.isNearBottom ?? false
            lastMeasuredNearBottom = liveBottomState?.isNearBottom ?? false
            lastMeasuredAtBottom = liveBottomState?.isAtBottom ?? false
            autoFollowEngaged = false
            keyboardBottomFollowIntent = false
        }
    }

    private func isConcreteSendBottomLanding(
        _ request: UserMessageSendPositionRequest,
        taskID: UUID,
        anchorID: ConversationBottomAnchorID,
        tailMessageID: UUID
    ) -> Bool {
        guard isCurrentUserMessageSendPositionRequest(request, taskID: taskID),
              !model.hasLaterMessages,
              currentConversationBottomAnchorID == anchorID,
              anchorID.messageIDs.last == tailMessageID,
              let geometry = currentNativeLandingGeometry(anchorID: anchorID) else { return false }
        if let gate = model.sendPresentationGate,
           gate.requestID == request.id,
           tailMessageID == gate.userMessageID {
            // The hidden reply is a real reserved row. Before releasing it,
            // require its current measurement, not an estimated content end.
            guard let user = geometry.frames[tailMessageID],
                  let reservation = geometry.frames[gate.assistantMessageID],
                  reservation.minY.isFinite, reservation.maxY.isFinite,
                  reservation.width.isFinite, reservation.height.isFinite,
                  reservation.width > 0, reservation.height > 0,
                  reservation.minY >= user.maxY,
                  abs(reservation.maxY - geometry.bottomSpacerFrame.minY) <= 2 else { return false }
        }
        // The collection's legal min-height is part of its real content size.
        // Its intrinsic spacer need not touch the viewport in a short chat.
        // Keep the same concrete row, idle and exact-offset requirements used
        // by native bottom navigation instead of the retired SwiftUI sentinel.
        return hasNativeConcreteBottomLanding(geometry, tailMessageID: tailMessageID)
    }

    private func awaitConcreteSendBottomLanding(
        _ request: UserMessageSendPositionRequest,
        taskID: UUID,
        anchorID: ConversationBottomAnchorID,
        tailMessageID: UUID
    ) async -> Bool {
        // A real UIScrollView can publish its idle/exact sample just after the
        // nominal SwiftUI duration. Observe a short bounded settle window with
        // no additional physical write; failure remains detached.
        for attempt in 0..<8 {
            if isConcreteSendBottomLanding(
                request,
                taskID: taskID,
                anchorID: anchorID,
                tailMessageID: tailMessageID
            ) {
                return true
            }
            guard isCurrentUserMessageSendPositionRequest(
                request,
                taskID: taskID
            ), currentConversationBottomAnchorID == anchorID else {
                return false
            }
            await awaitNextMainQueueTurn()
            if attempt < 7 {
                try? await Task.sleep(for: .milliseconds(16))
            }
        }
        return isConcreteSendBottomLanding(
            request,
            taskID: taskID,
            anchorID: anchorID,
            tailMessageID: tailMessageID
        )
    }

    private func isConcreteShortContentSendLanding(
        _ request: UserMessageSendPositionRequest,
        taskID: UUID,
        anchorID: ConversationBottomAnchorID,
        tailMessageID: UUID,
        liveBottomState: (
            isAtBottom: Bool,
            isNearBottom: Bool,
            isAtOrPastBottom: Bool,
            bottomOffsetY: CGFloat,
            contentOffsetY: CGFloat
        )?,
        hasUserDrivenMotion: Bool
    ) -> Bool {
        guard isCurrentUserMessageSendPositionRequest(request, taskID: taskID),
              !model.hasLaterMessages,
              currentConversationBottomAnchorID == anchorID,
              anchorID.messageIDs.last == tailMessageID,
              hasVisibleConcreteMessageFrame(
                tailMessageID,
                anchorID: anchorID
              ),
              let snapshot = latestConversationBottomAnchorFrame,
              snapshot.anchorID == anchorID,
              snapshot.frame.maxY > 0,
              snapshot.frame.minY < nativeViewportHeight else { return false }
        return hasShortContentTopSendHandoff(
            liveBottomState: liveBottomState,
            hasUserDrivenMotion: hasUserDrivenMotion
        )
    }

    private func hasShortContentTopSendHandoff(
        liveBottomState: (
            isAtBottom: Bool,
            isNearBottom: Bool,
            isAtOrPastBottom: Bool,
            bottomOffsetY: CGFloat,
            contentOffsetY: CGFloat
        )?,
        hasUserDrivenMotion: Bool
    ) -> Bool {
        guard !hasUserDrivenMotion,
              let liveBottomState,
              liveBottomState.isNearBottom,
              let scrollView = chatScrollViewBox.scrollView,
              scrollView.bounds.height > 0 else { return false }
        let minimumOffsetY = -scrollView.adjustedContentInset.top
        let maximumOffsetY = max(
            minimumOffsetY,
            scrollView.contentSize.height
                - scrollView.bounds.height
                + scrollView.adjustedContentInset.bottom
        )
        let isWithinNaturalOffsetRange =
            scrollView.contentOffset.y >= minimumOffsetY - 2
                && scrollView.contentOffset.y <= maximumOffsetY + 2
        let contentFitsUnadjustedViewport = scrollView.contentSize.height
            <= scrollView.bounds.height + 2
        // A short transcript can fill SwiftUI's adjusted viewport while still
        // being no taller than the underlying UIScrollView bounds. In that
        // state the top and bottom insets form a small natural offset range;
        // layout churn can leave the programmatic send animation anywhere in
        // that range even though every row remains visible. This is not a
        // detached reading position: authorize only this bounded, near-bottom,
        // no-user-motion handoff so the next growing reply can establish
        // ordinary streaming follow.
        return isWithinNaturalOffsetRange && contentFitsUnadjustedViewport
    }

    private func scheduleUserMessageSendPositioning(
        _ request: UserMessageSendPositionRequest,
        using scrollProxy: ChatTranscriptProxy
    ) {
        cancelCodeDisclosure(reason: "sendPositioning")
        cancelAutomaticReasoningCollapseOwner(reason: "sendPositioning")
        cancelMessageTargetNavigationForUserInteraction()
        guard model.pendingUserMessageSendPositionRequest == request else { return }
        guard request.conversationID == model.selectedConversationID,
              model.messages.contains(where: { $0.id == request.messageID }) else {
            model.consumeUserMessageSendPositionRequest(request.id)
            return
        }
        // Preserve the accepted first-message behavior: a brand-new empty chat
        // grows from the header and begins ordinary following when its assistant
        // placeholder arrives. The visual first-message marker deliberately
        // outlives the short follow-suppression marker, so key this decision to
        // the concrete first user row rather than placeholder callback order.
        guard !isFreshConversationFollowSuppressed,
              !isFreshConversationInitialSend(request) else {
            ChatBottomTrace.log(
                "SEND_POSITION_DROP reason=freshConversation"
                    + " message=\(ChatBottomTrace.shortID(request.messageID)) "
                    + chatBottomTraceState
            )
            model.consumeUserMessageSendPositionRequest(request.id)
            return
        }
        // The stable chat host can observe the same request from both onAppear
        // and onChange in one render turn. Restarting it would cancel the first
        // task; because both tasks share the request ID, the cancelled task can
        // otherwise clear its replacement and leave the pending request stuck.
        if activeUserMessageSendPositionRequestID == request.id,
           userMessageSendPositionTask != nil {
            ChatBottomTrace.log(
                "SEND_POSITION_SKIP reason=alreadyScheduled"
                    + " message=\(ChatBottomTrace.shortID(request.messageID)) "
                    + chatBottomTraceState
            )
            return
        }

        // A pending send fences future writers, but a proxy task accepted in a
        // prior turn can still be physically moving. Revoke only those older
        // non-keyboard owners before the keyboard-unified wait. The keyboard
        // pin/dismissal task itself remains untouched unless ordinary fallback
        // is actually selected below.
        let hadCompetingProxyOwner = navigationRequest != nil
            || pendingNavigationRequest != nil
            || navigationScrollTask != nil
            || isPositioningCurrentConversation
        navigationScrollTask?.cancel()
        navigationScrollTask = nil
        navigationRequest = nil
        cancelPendingMessageNavigation()
        navigationAnchorMessageID = nil
        streamingTailRecoveryTask?.cancel()
        streamingTailRecoveryTask = nil
        if isPositioningCurrentConversation {
            cancelConversationReturnPositioning()
        }
        if hadCompetingProxyOwner, isNativeScrollMotionInFlight {
            interruptNativeScrollMotion()
        }

        let unifiedHandoff = keyboardUnifiedSendHandoff.flatMap {
            $0.requestID == request.id
                && $0.conversationID == request.conversationID
                && $0.userMessageID == request.messageID
                ? $0
                : nil
        }
        if unifiedHandoff != nil, isComposerKeyboardPresented {
            ChatBottomTrace.log(
                "SEND_LIFECYCLE_WAIT phase=keyboardUnifiedTrajectory"
                    + " request=\(ChatBottomTrace.shortID(request.id))"
                    + " message=\(ChatBottomTrace.shortID(request.messageID)) "
                    + chatBottomTraceState
            )
            return
        }
        if unifiedHandoff != nil,
           finishKeyboardUnifiedSendHandoffIfReady(request) {
            return
        }

        // A dismissing keyboard need not move a detached transcript. Wait for
        // a real viewport owner, not keyboardDidHide, so its existing send
        // placement can overlap the bubble entrance without another delay.
        if nativeTranscriptDriver.externalViewportMotion {
            ChatBottomTrace.log(
                "SEND_LIFECYCLE_WAIT phase=keyboardViewportMotion"
                    + " request=\(ChatBottomTrace.shortID(request.id)) "
                    + chatBottomTraceState
            )
            return
        }

        // Only the ordinary keyboard-cleared fallback takes new proxy
        // ownership. The keyboard-unified waits above deliberately keep their
        // established dismissal trajectory intact. Before publishing this
        // fallback's native release token, synchronously revoke every older
        // writer; a duplicate observer was already rejected above.
        let releaseID = SendPositionNativeReleaseID(
            requestID: request.id,
            sourceAnchorID: currentConversationBottomAnchorID
        )
        navigationScrollTask?.cancel()
        navigationScrollTask = nil
        navigationRequest = nil
        cancelPendingMessageNavigation()
        navigationAnchorMessageID = nil
        pendingKeyboardViewportPin = nil
        cancelKeyboardNativeSettleWatcher()
        invalidateKeyboardDismissalTransition()
        keyboardViewportPinTask?.cancel()
        keyboardViewportPinTask = nil
        userScrollIdleTask?.cancel()
        userScrollIdleTask = nil
        streamingTailRecoveryTask?.cancel()
        streamingTailRecoveryTask = nil
        if isPositioningCurrentConversation {
            cancelConversationReturnPositioning()
        }
        if acknowledgedSendPositionNativeRelease != releaseID,
           isNativeScrollMotionInFlight {
            interruptNativeScrollMotion()
        }

        let stagedAssistantMessageID = model.sendPresentationGate.flatMap {
            gate in
            gate.requestID == request.id
                && gate.conversationID == request.conversationID
                && gate.userMessageID == request.messageID
                ? gate.assistantMessageID
                : nil
        }
        // A keyboard-unified handoff may already have released the projection
        // gate before it falls back to this ordinary task. Preserve that same
        // canonical assistant identity instead of guessing from a later tail.
        let expectedAssistantMessageID = stagedAssistantMessageID
            ?? unifiedHandoff?.assistantMessageID
        // Only the genuinely detached staged-send path needs physical
        // completion. Near-bottom and keyboard-unified sends retain 4744's
        // accepted timing. Waiting for the exact user-row animation to leave
        // the transaction prevents a logical completion from racing the
        // current native row-frame acknowledgement.
        let shouldAwaitOffBottomSendPhysicalCompletion =
            stagedAssistantMessageID != nil
            && !isSendPresentationUserFrameReady(request)
            && !(currentUIKitBottomState?.isNearBottom ?? lastKnownNearBottom)

        guard acknowledgedSendPositionNativeRelease == releaseID else {
            if sendPositionNativeReleaseRequest != releaseID {
                sendPositionNativeReleaseRequest = releaseID
                acknowledgedSendPositionNativeRelease = nil
                autoFollowEngaged = false
                ChatBottomTrace.log(
                    "SEND_POSITION_WAIT phase=nativeRelease"
                        + " request=\(ChatBottomTrace.shortID(request.id)) "
                        + chatBottomTraceState
                )
            }
            return
        }
        sendPositionNativeReleaseRequest = nil

        guard !hasConcreteNativeUserScrollOwnership else {
            ChatBottomTrace.log(
                "SEND_POSITION_DROP reason=userNativeMotionBeforeStart"
                    + " request=\(ChatBottomTrace.shortID(request.id)) "
                    + chatBottomTraceState
            )
            clearSendPositionNativeRelease(for: request.id)
            isUserScrollActive = true
            autoFollowEngaged = false
            model.consumeUserMessageSendPositionRequest(request.id)
            return
        }

        userMessageSendPositionTask?.cancel()
        userMessageSendPositionTask = nil
        let taskID = UUID()
        activeUserMessageSendPositionRequestID = request.id
        activeUserMessageSendPositionTaskID = taskID

        pendingKeyboardViewportPin = nil
        cancelKeyboardNativeSettleWatcher()
        invalidateKeyboardDismissalTransition()
        userScrollIdleTask?.cancel()
        userScrollIdleTask = nil
        streamingTailRecoveryTask?.cancel()
        streamingTailRecoveryTask = nil
        keyboardViewportPinTask?.cancel()
        keyboardViewportPinTask = nil
        navigationScrollTask?.cancel()
        navigationScrollTask = nil
        navigationRequest = nil
        cancelPendingMessageNavigation()
        navigationAnchorMessageID = nil
        if isPositioningCurrentConversation {
            cancelConversationReturnPositioning()
        }
        // The matching release receipt already ended the previous owner at
        // its visible position. A delayed phase event must not stop it again:
        // UIScrollView would clamp that position before our animator starts.
        isNativeVerticalScrollMotionArmed = false
        isNativeScrollPhaseActive = false
        isUserScrollActive = true
        autoFollowEngaged = false
        lastKnownNearBottom = false
        lastMeasuredNearBottom = false
        lastMeasuredAtBottom = false
        keyboardBottomFollowIntent = false

        let userHostID = conversationMessageHostID(for: request.messageID)
        ChatBottomTrace.log(
            "SEND_POSITION_SCHEDULE"
                + " message=\(ChatBottomTrace.shortID(request.messageID)) "
                + chatBottomTraceState
        )
        userMessageSendPositionTask = Task { @MainActor in
            await Task.yield()
            guard !Task.isCancelled,
                  isCurrentUserMessageSendPositionRequest(request, taskID: taskID),
                  !hasConcreteNativeUserScrollOwnership else {
                abandonUserMessageSendPositioningTask(request, taskID: taskID)
                return
            }

            let ownsStagedPresentation = stagedAssistantMessageID != nil
                && model.sendPresentationGate?.requestID == request.id
            let usesKeyboardUnifiedTrajectory = unifiedHandoff != nil
                && keyboardUnifiedSendHandoff == unifiedHandoff
            // A visible, current user row has already been materialized. Its
            // send destination is the reserved reply's bottom, not a point
            // inside the user row followed by a second bottom animation.
            // The native bottom command measures its real tail before ACK;
            // the concrete user + reservation landing is checked below too.
            let visibleStagedAnchorID: ConversationBottomAnchorID? =
                ownsStagedPresentation
                    && !model.hasLaterMessages
                    && isSendPresentationUserFrameReady(request)
                    ? currentConversationBottomAnchorID : nil
            let measuredStagedAnchorID: ConversationBottomAnchorID? = {
                let anchorID = currentConversationBottomAnchorID
                // The staged assistant already reserves a real row. When the
                // entire bounded window is measured, its bottom is a concrete
                // destination before buffered reply text is published. Keep
                // that stable projection through the one send animation.
                guard ownsStagedPresentation,
                      !model.hasLaterMessages,
                      anchorID.messageIDs.count <= 24,
                      anchorID.messageIDs.last == request.messageID,
                      messageFramesAnchorID == anchorID,
                      let assistantID = stagedAssistantMessageID,
                      let userFrame = validConcreteMessageFrame(
                        request.messageID, anchorID: anchorID
                      ),
                      let reservation = messageFrames[assistantID],
                      reservation.minX.isFinite,
                      reservation.minY.isFinite,
                      reservation.maxY.isFinite,
                      reservation.width.isFinite,
                      reservation.height.isFinite,
                      reservation.width > 0,
                      reservation.height > 0,
                      reservation.minY >= userFrame.maxY,
                      let sentinel = latestConversationBottomAnchorFrame,
                      sentinel.anchorID == anchorID,
                      sentinel.frame.minY.isFinite,
                      sentinel.frame.maxY.isFinite,
                      nativeViewportHeight.isFinite,
                      nativeViewportHeight > 0,
                      let bottomState = currentUIKitBottomState,
                      abs(sentinel.frame.minY - reservation.maxY) <= 2,
                      abs(sentinel.frame.height - composerBottomClearance) <= 2,
                      abs(
                        sentinel.frame.maxY - nativeViewportHeight
                            - (bottomState.bottomOffsetY - bottomState.contentOffsetY)
                      ) <= 2,
                      hasValidConcreteMessageFrames(for: anchorID)
                      else { return nil }
                return anchorID
            }()
            // An off-bottom send must reach the same concrete tail that the
            // completion check requires, even before its user row is visible.
            // A point inside a tall user row can finish above that tail.
            let offBottomStagedAnchorID: ConversationBottomAnchorID? = {
                let anchorID = currentConversationBottomAnchorID
                guard ownsStagedPresentation,
                      shouldAwaitOffBottomSendPhysicalCompletion,
                      !model.hasLaterMessages,
                      anchorID.messageIDs.last == request.messageID else { return nil }
                return anchorID
            }()
            let stagedBottomAnchorID = visibleStagedAnchorID
                ?? measuredStagedAnchorID
                ?? offBottomStagedAnchorID
            let usesOffBottomPhysicalCompletion = ownsStagedPresentation
                && (shouldAwaitOffBottomSendPhysicalCompletion
                    || stagedBottomAnchorID != nil)
            if usesKeyboardUnifiedTrajectory {
                ChatBottomTrace.log(
                    "SEND_INITIAL_PLACEMENT_SKIP reason=keyboardUnifiedTrajectory"
                        + " request=\(ChatBottomTrace.shortID(request.id))"
                        + " message=\(ChatBottomTrace.shortID(request.messageID)) "
                        + chatBottomTraceState
                )
            } else {
                // Materialized sends retain their existing ease-out. Detached
                // sends update the logical viewport as rows are measured, so
                // cell preparation and the changing bottom share one motion.
                traceScrollCommand(
                    source: visibleStagedAnchorID != nil
                        ? "sendPosition.visibleStagedBottom"
                        : measuredStagedAnchorID != nil
                        ? "sendPosition.stagedBottom"
                        : offBottomStagedAnchorID != nil
                        ? "sendPosition.offBottomStagedBottom"
                        : "sendPosition.userMessage",
                    target: stagedBottomAnchorID != nil
                        ? "stagedBottomSentinel"
                        : "messageHost:\(ChatBottomTrace.shortID(request.messageID))",
                    animation: usesOffBottomPhysicalCompletion && visibleStagedAnchorID == nil
                        ? "send"
                        : "easeOut"
                )
                let placementCompleted: Bool
                if let visibleStagedAnchorID {
                    placementCompleted = await scrollProxy.animate(
                        visibleStagedAnchorID, anchor: .bottom,
                        duration: chatSendPlacementDuration, timing: .easeOut
                    )
                } else if let stagedBottomAnchorID {
                    placementCompleted = await animateOffBottomSendPlacement(
                        to: stagedBottomAnchorID,
                        using: scrollProxy,
                        anchor: .bottom
                    )
                } else if ownsStagedPresentation {
                    if usesOffBottomPhysicalCompletion {
                        placementCompleted = await animateOffBottomSendPlacement(
                            to: userHostID,
                            using: scrollProxy
                        )
                    } else {
                        placementCompleted = await animateInitialSendPlacement(
                            to: userHostID,
                            using: scrollProxy
                        )
                    }
                } else {
                    placementCompleted = await animateInitialSendPlacement(
                        to: userHostID, using: scrollProxy
                    )
                }
                guard placementCompleted else {
                    abandonUserMessageSendPositioningTask(request, taskID: taskID)
                    return
                }
            }
            guard !Task.isCancelled,
                  isCurrentUserMessageSendPositionRequest(request, taskID: taskID) else {
                abandonUserMessageSendPositioningTask(request, taskID: taskID)
                return
            }

            if ownsStagedPresentation {
                if usesOffBottomPhysicalCompletion {
                    let reachedExactUserLanding =
                        await awaitConcreteOffBottomUserLanding(
                            request,
                            taskID: taskID
                        )
                    guard reachedExactUserLanding else {
                        ChatBottomTrace.log(
                            "SEND_POSITION_DROP reason=offBottomUserLandingNotExact"
                                + " request=\(ChatBottomTrace.shortID(request.id))"
                                + " user=\(ChatBottomTrace.shortID(request.messageID)) "
                                + chatBottomTraceState
                        )
                        abandonUserMessageSendPositioningTask(
                            request,
                            taskID: taskID
                        )
                        return
                    }
                    guard model.releaseSendPresentationGate(request.id) else {
                        abandonUserMessageSendPositioningTask(
                            request,
                            taskID: taskID
                        )
                        return
                    }
                    ChatBottomTrace.log(
                        "SEND_PRESENTATION_RELEASE reason=offBottomUserLandingExact"
                            + " request=\(ChatBottomTrace.shortID(request.id))"
                            + " user=\(ChatBottomTrace.shortID(request.messageID)) "
                            + chatBottomTraceState
                    )
                    // The first and only animated move is already at the real
                    // user tail. Re-enable follow now; the current assistant
                    // revision must publish a concrete tail before native
                    // content readiness can rebuild persistent `.bottom`.
                    finishUserMessageSendPositioning(
                        request,
                        taskID: taskID,
                        reachedExactBottom: true,
                        landingAnchorID: nil,
                        tailMessageID: nil,
                        preauthorizedExactConcreteHandoff: true
                    )
                    return
                }
                let userFrameReady = await awaitSendPresentationUserFrame(
                    request,
                    taskID: taskID,
                    observesInitialPlacement: !usesKeyboardUnifiedTrajectory
                )
                guard userFrameReady else {
                    ChatBottomTrace.log(
                        "SEND_POSITION_DROP reason=userFrameNotReadyPreserveViewport"
                            + " request=\(ChatBottomTrace.shortID(request.id))"
                            + " user=\(ChatBottomTrace.shortID(request.messageID)) "
                            + chatBottomTraceState
                    )
                    // Failure never submits a second physical target. In
                    // particular, a missing measured row does not authorize
                    // moving the detached reader to a different destination.
                    abandonUserMessageSendPositioningTask(
                        request,
                        taskID: taskID
                    )
                    return
                }
                if model.releaseSendPresentationGate(request.id) {
                    ChatBottomTrace.log(
                        "SEND_PRESENTATION_RELEASE reason=userFrameReady"
                            + " request=\(ChatBottomTrace.shortID(request.id))"
                            + " user=\(ChatBottomTrace.shortID(request.messageID)) "
                            + chatBottomTraceState
                    )
                }
                // Releasing the gate synchronously exposes the canonical
                // assistant row. Await its actual native publication below;
                // a fixed number of queued turns is not a layout receipt.
            }

            guard !Task.isCancelled,
                  isCurrentUserMessageSendPositionRequest(request, taskID: taskID) else {
                abandonUserMessageSendPositioningTask(request, taskID: taskID)
                return
            }
            let landingAnchorID = currentConversationBottomAnchorID
            guard !model.hasLaterMessages else {
                finishUserMessageSendPositioning(
                    request,
                    taskID: taskID,
                    reachedExactBottom: false,
                    landingAnchorID: nil,
                    tailMessageID: nil
                )
                return
            }
            let tailMessageID: UUID
            if let expectedAssistantMessageID {
                let messageIDs = landingAnchorID.messageIDs
                let stagedPairIsCanonical = messageIDs.count >= 2
                    && messageIDs[messageIDs.count - 2] == request.messageID
                    && messageIDs.last == expectedAssistantMessageID
                let assistantWasCanonicallyRemoved =
                    !messageIDs.contains(expectedAssistantMessageID)
                    && messageIDs.last == request.messageID
                guard stagedPairIsCanonical
                        || assistantWasCanonicallyRemoved else {
                    ChatBottomTrace.log(
                        "SEND_POSITION_DROP reason=unexpectedStagedTail"
                            + " request=\(ChatBottomTrace.shortID(request.id))"
                            + " assistant=\(ChatBottomTrace.shortID(expectedAssistantMessageID)) "
                            + chatBottomTraceState
                    )
                    finishUserMessageSendPositioning(
                        request,
                        taskID: taskID,
                        reachedExactBottom: false,
                        landingAnchorID: landingAnchorID,
                        tailMessageID: nil
                    )
                    return
                }
                tailMessageID = stagedPairIsCanonical
                    ? expectedAssistantMessageID
                    : request.messageID
            } else if let currentTailMessageID = landingAnchorID.messageIDs.last {
                tailMessageID = currentTailMessageID
            } else {
                finishUserMessageSendPositioning(
                    request,
                    taskID: taskID,
                    reachedExactBottom: false,
                    landingAnchorID: landingAnchorID,
                    tailMessageID: nil
                )
                return
            }
            guard !hasConcreteNativeUserScrollOwnership else {
                abandonUserMessageSendPositioningTask(request, taskID: taskID)
                return
            }
            let publication = NativeChatPublicationID(
                anchorID: landingAnchorID,
                layoutRequestID: activeCodeLayoutRequestID
            )
            guard await awaitNativeTranscriptPublication(publication, isCurrent: {
                isCurrentUserMessageSendPositionRequest(request, taskID: taskID)
                    && currentConversationBottomAnchorID == landingAnchorID
                    && activeCodeLayoutRequestID == publication.layoutRequestID
                    && !hasConcreteNativeUserScrollOwnership
            }), !Task.isCancelled,
                isCurrentUserMessageSendPositionRequest(request, taskID: taskID),
                currentConversationBottomAnchorID == landingAnchorID,
                activeCodeLayoutRequestID == publication.layoutRequestID,
                !hasConcreteNativeUserScrollOwnership else {
                abandonUserMessageSendPositioningTask(request, taskID: taskID)
                return
            }
            let duration: TimeInterval = 0.30
            traceScrollCommand(
                source: "sendPosition.bottom",
                target: "bottomSentinel",
                animation: "easeOut"
            )
            guard await scrollProxy.animate(landingAnchorID, anchor: .bottom,
                                            duration: duration, timing: .easeOut) else {
                abandonUserMessageSendPositioningTask(request, taskID: taskID)
                return
            }
            let reachedExactBottom = await awaitConcreteSendBottomLanding(
                request,
                taskID: taskID,
                anchorID: landingAnchorID,
                tailMessageID: tailMessageID
            )
            finishUserMessageSendPositioning(
                request,
                taskID: taskID,
                reachedExactBottom: reachedExactBottom,
                landingAnchorID: landingAnchorID,
                tailMessageID: tailMessageID
            )
        }
    }

    private func scheduleStreamingFollow() {
        let bottomAnchorID = currentConversationBottomAnchorID
        guard allowsConversationAutoFollow,
              !isFreshConversationFollowSuppressed,
              !isUserMessageSendPositioning,
              !isMessageTargetNavigationOwned,
              !ownsCurrentDoubleEdgeNavigation,
              automaticReasoningCollapseOwner == nil,
              !isCodeDisclosureInProgress,
              !model.hasLaterMessages,
              nativeConversationContentReadyAnchorID == bottomAnchorID,
              hasConcreteTailFrame(for: bottomAnchorID),
              autoFollowEngaged,
              !hasConcreteNativeUserScrollOwnership,
              !isUserScrollActive else { return }
        guard !nativeTranscriptDriver.isPinnedToBottom else { return }
        nativeTranscriptDriver.pinToBottom()
    }

    private func scheduleConcreteStreamingTailRecovery(
        anchorID: ConversationBottomAnchorID,
        tailMessageID: UUID,
        using scrollProxy: ChatTranscriptProxy
    ) {
        guard currentConversationBottomAnchorID == anchorID,
              anchorID.messageIDs.last == tailMessageID,
              !model.hasLaterMessages,
              allowsConversationAutoFollow,
              !isFreshConversationFollowSuppressed,
              !isUserMessageSendPositioning,
              !isMessageTargetNavigationOwned,
              !ownsCurrentDoubleEdgeNavigation,
              automaticReasoningCollapseOwner == nil,
              !isCodeDisclosureInProgress,
              autoFollowEngaged,
              !hasConcreteNativeUserScrollOwnership,
              !isUserScrollActive else { return }
        streamingTailRecoveryTask?.cancel()
        streamingTailRecoveryTask = Task { @MainActor in
            await awaitNextMainQueueTurn()
            guard !Task.isCancelled,
                  currentConversationBottomAnchorID == anchorID,
                  anchorID.messageIDs.last == tailMessageID,
                  !model.hasLaterMessages,
                  !isUserMessageSendPositioning,
                  !isMessageTargetNavigationOwned,
                  !ownsCurrentDoubleEdgeNavigation,
                  automaticReasoningCollapseOwner == nil,
                  !isCodeDisclosureInProgress,
                  autoFollowEngaged,
                  !hasConcreteNativeUserScrollOwnership,
                  !isUserScrollActive else { return }
            // Recovery targets the concrete assistant row only. The bottom
            // sentinel remains unauthorized until this exact row publishes a
            // valid frame in handleConversationBottomAnchorFrame.
            traceScrollCommand(
                source: "streamConcreteTailRecovery",
                target: "messageHost:\(ChatBottomTrace.shortID(tailMessageID))",
                animation: "disabled"
            )
            var transaction = Transaction()
            transaction.disablesAnimations = true
            let completed = await scrollProxy.animate(
                conversationMessageHostID(for: tailMessageID),
                anchor: .bottom, duration: 0, timing: .easeOut
            )
            guard completed, !Task.isCancelled,
                  currentConversationBottomAnchorID == anchorID else { return }
            streamingTailRecoveryTask = nil
        }
    }

    private func keyboardBottomOverlap(_ notification: Notification) -> (begin: CGFloat, end: CGFloat)? {
        guard let window = layoutMetrics.window ?? nativeTranscriptDriver.scrollView?.window,
              let screen = window.windowScene?.screen else { return nil }
        if let sender = notification.object as? UIScreen, sender !== screen { return nil }
        let bounds = window.bounds
        func overlap(for key: String) -> CGFloat {
            guard let frame = notification.userInfo?[key] as? CGRect, !frame.isEmpty else { return 0 }
            let local = window.convert(frame, from: screen.coordinateSpace)
            guard local.minX <= bounds.minX + 1, local.maxX >= bounds.maxX - 1,
                  local.maxY >= bounds.maxY - 1 else { return 0 }
            return bounds.intersection(local).height
        }
        return (overlap(for: UIResponder.keyboardFrameBeginUserInfoKey),
                overlap(for: UIResponder.keyboardFrameEndUserInfoKey))
    }

    private func updateKeyboardAnimationTiming(from notification: Notification, isOpening: Bool = false) {
        if let input = ComposerTextSelectionInteractionGate.focusedComposerInput,
           input.identity.conversationID == model.selectedConversationID {
            composerKeyboardMotionSource.inputView = input
        }
        let scrollView = nativeTranscriptDriver.scrollView
        let mayDeferOpening = isOpening && (isUserDrivenNativeScrollMotionInFlight || pendingKeyboardViewportPin != nil)
        if let duration = composerKeyboardMotionSource.updateViewportTiming(
            from: notification, mayDeferOpening: mayDeferOpening,
            conversationID: model.selectedConversationID, scrollView: scrollView
        ), duration.isFinite, duration >= 0 {
            let removed = composerKeyboardMotionSource.updateInputAnimations(
                duration: duration, conversationID: model.selectedConversationID, scrollView: scrollView,
                notification: notification, isOpening: isOpening,
                usesGlass: model.preferences.useLiquidGlassComposer
            )
            if duration == 0 {
                ChatBottomTrace.log("KEYBOARD_IMMEDIATE_INPUT removed=\(removed)")
            }
        }
    }

    private func requestKeyboardViewportPin(allowsFocusPending: Bool = false) {
        cancelCodeDisclosure(reason: "keyboardViewportPin")
        cancelAutomaticReasoningCollapseOwner(reason: "keyboardViewportPin")
        let baseIsEligible = allowsConversationAutoFollow
            && !isFreshConversationFollowSuppressed
            && !isUserMessageSendPositioning
            && !isMessageTargetNavigationOwned
            && !ownsCurrentDoubleEdgeNavigation
            && hasCurrentConcreteLatestBottomContent
            && !model.isDrawerPresented
            && !model.messages.isEmpty
        guard baseIsEligible else {
            ChatBottomTrace.log("KEYBOARD_PIN_DROP reason=ineligible " + chatBottomTraceState)
            return
        }

        let currentAnchorID = currentConversationBottomAnchorID
        if pendingKeyboardViewportPin?.anchorID != currentAnchorID {
            pendingKeyboardViewportPin = nil
        }
        let activeNavigationAction = navigationRequest?.action
            ?? pendingNavigationRequest?.action
        if let activeNavigationAction, activeNavigationAction != .bottom {
            pendingKeyboardViewportPin = nil
            cancelKeyboardNativeSettleWatcher()
            ChatBottomTrace.log("KEYBOARD_PIN_DROP reason=nonBottomNavigation " + chatBottomTraceState)
            return
        }

        let liveBottomState = currentUIKitBottomState
        let hasCurrentPending = pendingKeyboardViewportPin?.anchorID == currentAnchorID
        let hasSettledBottomIntent = keyboardBottomFollowIntent
            || liveBottomState?.isAtBottom == true
            || (autoFollowEngaged && !isUserScrollActive && lastMeasuredAtBottom)
        let hasBottomRubberBandIntent = isUserDrivenNativeScrollMotionInFlight
            && isNativeVerticalScrollMotionArmed
            && (liveBottomState?.isAtOrPastBottom == true
                || (liveBottomState == nil && lastMeasuredAtBottom))
        guard hasCurrentPending || hasSettledBottomIntent || hasBottomRubberBandIntent else {
            ChatBottomTrace.log("KEYBOARD_PIN_DROP reason=notBottomIntent " + chatBottomTraceState)
            return
        }

        if !hasCurrentPending {
            keyboardViewportPinGeneration &+= 1
            pendingKeyboardViewportPin = PendingKeyboardViewportPin(
                anchorID: currentAnchorID,
                generation: keyboardViewportPinGeneration,
                preKeyboardBottomOffsetY: liveBottomState?.bottomOffsetY,
                allowsViewportTransitionCommit: hasSettledBottomIntent
            )
        }

        // UIKit posts will-show/change immediately before its frame transition,
        // while the model FocusState can arrive one turn later. Keep this
        // current-revision token instead of dropping the first presentation.
        guard model.isComposerFocused else {
            guard allowsFocusPending else {
                ChatBottomTrace.log("KEYBOARD_PIN_RETAIN reason=awaitFocus " + chatBottomTraceState)
                return
            }
            ChatBottomTrace.log("KEYBOARD_PIN_QUEUED reason=preFocus " + chatBottomTraceState)
            return
        }

        if isUserDrivenNativeScrollMotionInFlight {
            // Preserve bottom-bound rubber-band intent without interrupting the
            // finger or deceleration. Programmatic `.animating` is deliberately
            // excluded; it must not deadlock a keyboard transition.
            keyboardViewportPinTask?.cancel()
            keyboardViewportPinTask = nil
            scheduleKeyboardNativeSettleWatcher()
            ChatBottomTrace.log("KEYBOARD_PIN_QUEUED reason=userMotion " + chatBottomTraceState)
            return
        }

        if let pendingKeyboardViewportPin,
           pendingKeyboardViewportPinHasReachedBottom(pendingKeyboardViewportPin) {
            consumePendingKeyboardViewportPinIfPossible(isAtBottom: liveBottomState?.isAtBottom == true)
            return
        }

        // No current-revision pre-transition authorization was captured. Keep
        // the strict exact-bottom fallback; proximity alone never steals a
        // reading position.
        let bottomState = refreshMeasuredBottomStateFromUIKit()
        guard bottomState.isAtBottom else {
            ChatBottomTrace.log("KEYBOARD_PIN_RETRY reason=notExact " + chatBottomTraceState)
            retryKeyboardViewportPinAfterScrollSettles()
            return
        }
        pendingKeyboardViewportPin = nil
        applyKeyboardViewportPin()
    }

    private func consumePendingKeyboardViewportPinIfPossible(isAtBottom: Bool) {
        guard let pendingKeyboardViewportPin else { return }
        let isCurrent = pendingKeyboardViewportPin.anchorID
            == currentConversationBottomAnchorID
        let navigationActions = [navigationRequest?.action, pendingNavigationRequest?.action]
            .compactMap { $0 }
        let navigationAllowsBottomCommit = navigationActions.allSatisfy { $0 == .bottom }
        let contextIsEligible = isCurrent
            && allowsConversationAutoFollow
            && !isFreshConversationFollowSuppressed
            && !isMessageTargetNavigationOwned
            && !ownsCurrentDoubleEdgeNavigation
            && hasCurrentConcreteLatestBottomContent
            && !model.isDrawerPresented
            && !model.messages.isEmpty
            && navigationAllowsBottomCommit
        guard contextIsEligible else {
            self.pendingKeyboardViewportPin = nil
            cancelKeyboardNativeSettleWatcher()
            ChatBottomTrace.log("KEYBOARD_PENDING_DROP exact=\(isAtBottom) " + chatBottomTraceState)
            return
        }
        guard model.isComposerFocused else {
            ChatBottomTrace.log("KEYBOARD_PENDING_RETAIN reason=awaitFocus " + chatBottomTraceState)
            return
        }
        guard !isVerticalScrollGestureActive else {
            scheduleKeyboardNativeSettleWatcher()
            ChatBottomTrace.log("KEYBOARD_PENDING_RETAIN reason=gesture " + chatBottomTraceState)
            return
        }
        let reachedAuthorizedBottom = isAtBottom
            || pendingKeyboardViewportPinHasReachedBottom(pendingKeyboardViewportPin)
        guard reachedAuthorizedBottom else {
            ChatBottomTrace.log("KEYBOARD_PENDING_RETAIN reason=notExact " + chatBottomTraceState)
            return
        }
        guard !isUserDrivenNativeScrollMotionInFlight else {
            scheduleKeyboardNativeSettleWatcher()
            ChatBottomTrace.log("KEYBOARD_PENDING_RETAIN reason=nativeMotion " + chatBottomTraceState)
            return
        }
        let bottomState = refreshMeasuredBottomStateFromUIKit()
        guard bottomState.isAtBottom || reachedAuthorizedBottom else {
            scheduleKeyboardNativeSettleWatcher()
            ChatBottomTrace.log("KEYBOARD_PENDING_RETAIN reason=uikitNotExact " + chatBottomTraceState)
            return
        }
        self.pendingKeyboardViewportPin = nil
        ChatBottomTrace.log("KEYBOARD_PENDING_CONSUME " + chatBottomTraceState)
        applyKeyboardViewportPin()
    }

    @discardableResult
    private func applyKeyboardViewportPin(measuredReadingTailID: UUID? = nil) -> Bool {
        guard !isMessageTargetNavigationOwned,
              !ownsCurrentDoubleEdgeNavigation,
              hasCurrentConcreteLatestBottomContent(measuredReadingTailID: measuredReadingTailID) else {
            pendingKeyboardViewportPin = nil
            keyboardBottomFollowIntent = false
            cancelKeyboardNativeSettleWatcher()
            ChatBottomTrace.log(
                "KEYBOARD_PIN_DROP reason=messageTarget "
                    + chatBottomTraceState
            )
            return false
        }
        ChatBottomTrace.log("KEYBOARD_PIN_BEGIN " + chatBottomTraceState)
        if keyboardViewportPinTask != nil {
            ChatBottomTrace.log("KEYBOARD_TASK_CANCEL source=pinAccept " + chatBottomTraceState)
        }
        pendingKeyboardViewportPin = nil
        cancelKeyboardNativeSettleWatcher()
        keyboardViewportPinTask?.cancel()
        keyboardViewportPinTask = nil
        invalidateKeyboardDismissalTransition()
        keyboardViewportPinAllowsUnfocused = false
        keyboardBottomFollowIntent = true
        keyboardScrollActivityIgnoreUntil = Date().addingTimeInterval(0.45)
        isUserScrollActive = false
        userScrollIdleTask?.cancel()
        userScrollIdleTask = nil
        autoFollowEngaged = true
        lastKnownNearBottom = true
        keyboardDismissalViewportPinRequest = nil
        keyboardViewportPinRequest += 1
        ChatBottomTrace.log("KEYBOARD_PIN_REQUEST value=\(keyboardViewportPinRequest) " + chatBottomTraceState)
        return true
    }

    private func retryKeyboardViewportPinAfterScrollSettles() {
        if keyboardViewportPinTask != nil {
            ChatBottomTrace.log("KEYBOARD_TASK_CANCEL source=retryReschedule " + chatBottomTraceState)
        }
        keyboardViewportPinTask?.cancel()
        let conversationID = model.selectedConversationID
        ChatBottomTrace.log(
            "KEYBOARD_PIN_RETRY_SCHEDULE conv=\(ChatBottomTrace.shortID(conversationID)) "
                + chatBottomTraceState
        )
        keyboardViewportPinTask = Task { @MainActor in
            // Scroll geometry settles just after the finger lifts when a user
            // has returned from older content to the bottom.  Wait briefly for
            // that measurement rather than treating the stale `false` as a
            // decision to keep the keyboard from moving the transcript.
            for delay in [0, 20, 70, 140] {
                if delay == 0 {
                    await Task.yield()
                } else {
                    try? await Task.sleep(for: .milliseconds(delay))
                }
                guard !Task.isCancelled else {
                    ChatBottomTrace.log(
                        "KEYBOARD_PIN_RETRY_CANCELLED delay=\(delay) conv=\(ChatBottomTrace.shortID(conversationID)) "
                            + chatBottomTraceState
                    )
                    return
                }
                let isStillEligible = model.selectedConversationID == conversationID
                    && allowsConversationAutoFollow
                    && model.isComposerFocused
                    && !isFreshConversationFollowSuppressed
                    && !isMessageTargetNavigationOwned
                    && !model.isDrawerPresented
                    && !isVerticalScrollGestureActive
                guard isStillEligible else {
                    ChatBottomTrace.log(
                        "KEYBOARD_PIN_RETRY_ABORT delay=\(delay) conv=\(ChatBottomTrace.shortID(conversationID)) "
                            + chatBottomTraceState
                    )
                    return
                }
                if isUserDrivenNativeScrollMotionInFlight {
                    requestKeyboardViewportPin()
                    return
                }
                guard refreshMeasuredBottomStateFromUIKit().isAtBottom else { continue }
                ChatBottomTrace.log("KEYBOARD_PIN_RETRY_READY delay=\(delay) " + chatBottomTraceState)
                requestKeyboardViewportPin()
                return
            }
            keyboardViewportPinTask = nil
            ChatBottomTrace.log("KEYBOARD_PIN_RETRY_EXHAUSTED " + chatBottomTraceState)
        }
    }

    private func requestKeyboardDismissalViewportPin(
        _ notification: Notification,
        pendingOpenWasBottomIntent: Bool = false
    ) {
        let isEligible = allowsConversationAutoFollow
            && !isFreshConversationFollowSuppressed
            && !isUserMessageSendPositioning
            && !isMessageTargetNavigationOwned
            && !ownsCurrentDoubleEdgeNavigation
            && hasCurrentConcreteLatestBottomContent
            && !model.isDrawerPresented
            && !model.messages.isEmpty
        guard isEligible else {
            ChatBottomTrace.log(
                "KEYBOARD_HIDE branch=drop-ineligible \(keyboardNotificationTrace(notification)) "
                    + chatBottomTraceState
            )
            return
        }
        let duration = (notification.userInfo?[UIResponder.keyboardAnimationDurationUserInfoKey] as? NSNumber)?.doubleValue ?? 0.25
        let normalizedDuration = max(0.01, duration)
        let liveBottomState = currentUIKitBottomState
        let retainedBottomFollowIntent = keyboardBottomFollowIntent
            && (liveBottomState.map {
                $0.isAtBottom
                    || (isUserDrivenNativeScrollMotionInFlight && $0.isAtOrPastBottom)
            } ?? (!isUserScrollActive && lastMeasuredAtBottom))
        let wasFollowingBottom = pendingOpenWasBottomIntent
            || retainedBottomFollowIntent
            || (autoFollowEngaged
                && !isUserScrollActive
                && (liveBottomState?.isAtBottom ?? lastMeasuredAtBottom))
        if pendingOpenWasBottomIntent {
            // The keyboard began while a bottom-bound native motion still owned
            // the ScrollView. Convert the queued open into dismissal intent so
            // the transcript can finish with the keyboard after true idle.
            keyboardBottomFollowIntent = true
        }
        ChatBottomTrace.log(
            "KEYBOARD_HIDE_DECIDE following=\(wasFollowingBottom) \(keyboardNotificationTrace(notification)) "
                + chatBottomTraceState
        )
        guard wasFollowingBottom else {
            isKeyboardDismissalGeometryRecoveryActive = false
            ChatBottomTrace.log("KEYBOARD_HIDE branch=drop-notFollowing " + chatBottomTraceState)
            return
        }

        if isUserDrivenNativeScrollMotionInFlight {
            // The keyboard can start hiding while a bottom rubber-band is still
            // decelerating. Preserve the pre-drag bottom intent and resume only
            // if native scrolling really settles back at the exact bottom.
            pendingKeyboardDismissalDeadline = Date().addingTimeInterval(normalizedDuration)
            ChatBottomTrace.log(
                "KEYBOARD_HIDE branch=pending normalized=\(String(format: "%.3f", normalizedDuration)) "
                    + chatBottomTraceState
            )
            scheduleKeyboardNativeSettleWatcher()
            return
        }
        ChatBottomTrace.log(
            "KEYBOARD_HIDE branch=begin normalized=\(String(format: "%.3f", normalizedDuration)) "
                + chatBottomTraceState
        )
        beginKeyboardDismissalViewportPin(duration: normalizedDuration)
    }

    private func beginKeyboardDismissalViewportPin(duration: TimeInterval) {
        cancelCodeDisclosure(reason: "keyboardDismissal")
        cancelAutomaticReasoningCollapseOwner(reason: "keyboardDismissal")
        guard !isMessageTargetNavigationOwned,
              !ownsCurrentDoubleEdgeNavigation,
              hasCurrentConcreteLatestBottomContent else {
            pendingKeyboardDismissalDeadline = nil
            keyboardBottomFollowIntent = false
            isKeyboardDismissalGeometryRecoveryActive = false
            ChatBottomTrace.log(
                "KEYBOARD_HIDE branch=drop-messageTarget "
                    + chatBottomTraceState
            )
            return
        }
        pendingKeyboardDismissalDeadline = nil
        cancelKeyboardNativeSettleWatcher()
        // This branch is only entered for an authorized bottom-follow intent
        // with no concrete user motion still owning the scroll view.
        isUserScrollActive = false
        userScrollIdleTask?.cancel()
        userScrollIdleTask = nil
        autoFollowEngaged = allowsConversationAutoFollow
        lastKnownNearBottom = true
        keyboardDismissalTransitionGeneration &+= 1
        keyboardViewportPinAllowsUnfocused = true
        keyboardDismissalAnimationDuration = duration
        isKeyboardDismissalTransition = true
        isKeyboardDismissalGeometryRecoveryActive = true
        keyboardScrollActivityIgnoreUntil = Date().addingTimeInterval(duration + 0.1)
        keyboardViewportPinTask?.cancel()
        keyboardViewportPinTask = nil
        ChatBottomTrace.log(
            "KEYBOARD_DISMISS_CANCEL_FOLLOW"
                + " stream=\(streamingTailRecoveryTask != nil) "
                + chatBottomTraceState
        )
        streamingTailRecoveryTask?.cancel()
        streamingTailRecoveryTask = nil
        let dismissalRequest = keyboardViewportPinRequest + 1
        keyboardDismissalViewportPinRequest = dismissalRequest
        keyboardViewportPinRequest = dismissalRequest
        ChatBottomTrace.log(
            "KEYBOARD_DISMISS_BEGIN generation=\(keyboardDismissalTransitionGeneration)"
                + " duration=\(String(format: "%.3f", duration)) "
                + chatBottomTraceState
        )
    }

    private func resumePendingKeyboardDismissalViewportPinIfPossible() {
        guard let deadline = pendingKeyboardDismissalDeadline else { return }
        guard !isMessageTargetNavigationOwned,
              !ownsCurrentDoubleEdgeNavigation,
              hasCurrentConcreteLatestBottomContent else {
            pendingKeyboardDismissalDeadline = nil
            keyboardBottomFollowIntent = false
            isKeyboardDismissalGeometryRecoveryActive = false
            cancelKeyboardNativeSettleWatcher()
            ChatBottomTrace.log(
                "KEYBOARD_PENDING_RESUME_DROP reason=messageTarget "
                    + chatBottomTraceState
            )
            return
        }
        ChatBottomTrace.log(
            "KEYBOARD_PENDING_RESUME_CHECK remaining=\(ChatBottomTrace.remaining(until: deadline)) "
                + chatBottomTraceState
        )
        guard keyboardBottomFollowIntent else {
            pendingKeyboardDismissalDeadline = nil
            isKeyboardDismissalGeometryRecoveryActive = false
            ChatBottomTrace.log("KEYBOARD_PENDING_RESUME_DROP reason=noIntent " + chatBottomTraceState)
            return
        }
        guard !isUserDrivenNativeScrollMotionInFlight else {
            ChatBottomTrace.log("KEYBOARD_PENDING_RESUME_RETAIN reason=nativeMotion " + chatBottomTraceState)
            scheduleKeyboardNativeSettleWatcher()
            return
        }
        guard refreshMeasuredBottomStateFromUIKit().isAtBottom else {
            ChatBottomTrace.log("KEYBOARD_PENDING_RESUME_RETAIN reason=notExact " + chatBottomTraceState)
            scheduleKeyboardNativeSettleWatcher()
            return
        }
        guard !isUserScrollActive else {
            ChatBottomTrace.log("KEYBOARD_PENDING_RESUME_RETAIN reason=userActive " + chatBottomTraceState)
            scheduleKeyboardNativeSettleWatcher()
            return
        }
        guard !model.isDrawerPresented else {
            pendingKeyboardDismissalDeadline = nil
            isKeyboardDismissalGeometryRecoveryActive = false
            ChatBottomTrace.log("KEYBOARD_PENDING_RESUME_DROP reason=drawer " + chatBottomTraceState)
            return
        }
        pendingKeyboardDismissalDeadline = nil
        let remainingDuration = deadline.timeIntervalSinceNow
        guard remainingDuration > 0 else {
            // The keyboard has already finished. Re-arm the native edge without
            // moving content so the next keyboard transition starts correctly.
            nativeBottomEdgeRearmRequest &+= 1
            keyboardBottomFollowIntent = false
            isKeyboardDismissalGeometryRecoveryActive = false
            ChatBottomTrace.log(
                "KEYBOARD_PENDING_EXPIRED_REARM value=\(nativeBottomEdgeRearmRequest) "
                    + chatBottomTraceState
            )
            return
        }
        ChatBottomTrace.log(
            "KEYBOARD_PENDING_RESUME_BEGIN remaining=\(String(format: "%.3f", remainingDuration)) "
                + chatBottomTraceState
        )
        beginKeyboardDismissalViewportPin(duration: remainingDuration)
    }

    private var currentUIKitBottomState: (
        isAtBottom: Bool,
        isNearBottom: Bool,
        isAtOrPastBottom: Bool,
        bottomOffsetY: CGFloat,
        contentOffsetY: CGFloat
    )? {
        guard let scrollView = chatScrollViewBox.scrollView,
              scrollView.bounds.height > 0 else { return nil }
        let minimumOffsetY = -scrollView.adjustedContentInset.top
        let bottomOffsetY = max(
            minimumOffsetY,
            scrollView.contentSize.height
                - scrollView.bounds.height
                + scrollView.adjustedContentInset.bottom
        )
        let signedDistance = bottomOffsetY - scrollView.contentOffset.y
        return (
            isAtBottom: abs(signedDistance) <= 2,
            isNearBottom: signedDistance <= 56,
            isAtOrPastBottom: signedDistance <= 2,
            bottomOffsetY: bottomOffsetY,
            contentOffsetY: scrollView.contentOffset.y
        )
    }

    private func refreshMeasuredBottomStateFromUIKit() -> (isAtBottom: Bool, isNearBottom: Bool) {
        let state = currentUIKitBottomState.map {
            (isAtBottom: $0.isAtBottom, isNearBottom: $0.isNearBottom)
        } ?? (isAtBottom: lastMeasuredAtBottom, isNearBottom: lastMeasuredNearBottom)
        lastMeasuredAtBottom = state.isAtBottom
        lastMeasuredNearBottom = state.isNearBottom
        return state
    }

    private func pendingKeyboardViewportPinHasReachedBottom(
        _ pending: PendingKeyboardViewportPin
    ) -> Bool {
        guard pending.anchorID == currentConversationBottomAnchorID else { return false }
        if let preKeyboardBottomOffsetY = pending.preKeyboardBottomOffsetY,
           let contentOffsetY = currentUIKitBottomState?.contentOffsetY {
            return contentOffsetY >= preKeyboardBottomOffsetY - 2
        }
        return pending.allowsViewportTransitionCommit
            || (currentUIKitBottomState?.isAtBottom ?? lastMeasuredAtBottom)
    }

    private func scheduleKeyboardNativeSettleWatcher() {
        guard pendingKeyboardViewportPin != nil
                || pendingKeyboardDismissalDeadline != nil else { return }
        keyboardNativeSettleGeneration &+= 1
        let generation = keyboardNativeSettleGeneration
        keyboardNativeSettleTask?.cancel()
        keyboardNativeSettleTask = Task { @MainActor in
            // This watcher never submits scroll commands while native motion is
            // active. It bridges the layout turn where the native phase and
            // root geometry publish idle and exact in opposite
            // orders. A strict exact-bottom fact is still required for one commit.
            for frame in 0..<120 {
                if frame == 0 {
                    await Task.yield()
                } else {
                    try? await Task.sleep(for: .milliseconds(16))
                }
                guard !Task.isCancelled,
                      generation == keyboardNativeSettleGeneration else { return }
                let hasPendingOpen = pendingKeyboardViewportPin?.positionRequest
                    == currentConversationPositionRequest
                let hasPendingHide = pendingKeyboardDismissalDeadline != nil
                guard hasPendingOpen || hasPendingHide else {
                    keyboardNativeSettleTask = nil
                    return
                }
                guard allowsConversationAutoFollow,
                      !isMessageTargetNavigationOwned,
                      !ownsCurrentDoubleEdgeNavigation,
                      hasCurrentConcreteLatestBottomContent,
                      !model.isDrawerPresented,
                      !model.messages.isEmpty else {
                    pendingKeyboardViewportPin = nil
                    pendingKeyboardDismissalDeadline = nil
                    keyboardBottomFollowIntent = false
                    isKeyboardDismissalGeometryRecoveryActive = false
                    keyboardNativeSettleTask = nil
                    return
                }
                guard !isUserDrivenNativeScrollMotionInFlight else { continue }

                let bottomState = currentUIKitBottomState
                let isAtBottom = bottomState?.isAtBottom ?? lastMeasuredAtBottom
                let isNearBottom = bottomState?.isNearBottom ?? lastMeasuredNearBottom
                lastMeasuredAtBottom = isAtBottom
                lastMeasuredNearBottom = isNearBottom
                if let pendingKeyboardViewportPin,
                   pendingKeyboardViewportPinHasReachedBottom(pendingKeyboardViewportPin) {
                    isUserScrollActive = false
                    consumePendingKeyboardViewportPinIfPossible(isAtBottom: isAtBottom)
                    if self.pendingKeyboardViewportPin == nil {
                        return
                    }
                    // FocusState can trail the UIKit notification by a turn.
                    // Keep the authorized token alive instead of classifying
                    // the resized viewport as a detached/far reading position.
                    continue
                }
                if isAtBottom {
                    lastKnownNearBottom = true
                    isUserScrollActive = false
                    if hasPendingHide {
                        resumePendingKeyboardDismissalViewportPinIfPossible()
                    } else {
                        consumePendingKeyboardViewportPinIfPossible(isAtBottom: true)
                    }
                    return
                }
                if !isNearBottom {
                    pendingKeyboardViewportPin = nil
                    pendingKeyboardDismissalDeadline = nil
                    keyboardBottomFollowIntent = false
                    isKeyboardDismissalGeometryRecoveryActive = false
                    keyboardNativeSettleTask = nil
                    ChatBottomTrace.log("KEYBOARD_SETTLE_DROP reason=idleFar " + chatBottomTraceState)
                    return
                }
            }
            if generation == keyboardNativeSettleGeneration {
                pendingKeyboardViewportPin = nil
                pendingKeyboardDismissalDeadline = nil
                keyboardBottomFollowIntent = false
                isKeyboardDismissalGeometryRecoveryActive = false
                keyboardNativeSettleTask = nil
                ChatBottomTrace.log("KEYBOARD_SETTLE_WATCH_EXHAUSTED cleared=true " + chatBottomTraceState)
            }
        }
    }

    private func cancelKeyboardNativeSettleWatcher() {
        keyboardNativeSettleGeneration &+= 1
        keyboardNativeSettleTask?.cancel()
        keyboardNativeSettleTask = nil
    }

    private func scheduleKeyboardViewportPin() {
        keyboardViewportPinTask?.cancel()
        keyboardViewportPinTask = nil
        guard isKeyboardDismissalTransition,
              let duration = keyboardDismissalAnimationDuration else { return }
        let generation = keyboardDismissalTransitionGeneration
        let anchorID = currentConversationBottomAnchorID
        keyboardViewportPinTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(duration))
            guard !Task.isCancelled,
                  generation == keyboardDismissalTransitionGeneration,
                  currentConversationBottomAnchorID == anchorID else { return }
            isKeyboardDismissalTransition = false
            keyboardDismissalAnimationDuration = nil
            keyboardViewportPinAllowsUnfocused = false
            keyboardBottomFollowIntent = false
            isKeyboardDismissalGeometryRecoveryActive = false
            keyboardDismissalViewportPinRequest = nil
            keyboardViewportPinTask = nil
        }
    }

    private func invalidateKeyboardDismissalTransition() {
        cancelKeyboardNativeSettleWatcher()
        keyboardDismissalTransitionGeneration &+= 1
        isKeyboardDismissalTransition = false
        isKeyboardDismissalGeometryRecoveryActive = false
        keyboardDismissalViewportPinRequest = nil
        keyboardDismissalAnimationDuration = nil
        keyboardViewportPinAllowsUnfocused = false
        pendingKeyboardDismissalDeadline = nil
        keyboardScrollActivityIgnoreUntil = .distantPast
    }

    private func scheduleConversationReturn(using scrollProxy: ChatTranscriptProxy) {
        guard model.heldReadingTurn == nil, !model.messages.isEmpty else { return }
        cancelCodeDisclosure(reason: "conversationReturn")
        cancelAutomaticReasoningCollapseOwner(reason: "conversationReturn")
        guard !isMessageTargetNavigationOwned else {
            ChatBottomTrace.log(
                "CONVERSATION_RETURN_DROP reason=messageTarget "
                    + chatBottomTraceState
            )
            return
        }
        ChatBottomTrace.log(
            "CONVERSATION_RETURN_SCHEDULE"
                + " cancelStream=\(streamingTailRecoveryTask != nil)"
                + " cancelReturn=\(conversationReturnTask != nil)"
                + " cancelKeyboard=\(keyboardViewportPinTask != nil) "
                + chatBottomTraceState
        )
        pendingKeyboardViewportPin = nil
        cancelKeyboardNativeSettleWatcher()
        userScrollIdleTask?.cancel()
        streamingTailRecoveryTask?.cancel()
        conversationReturnTask?.cancel()
        keyboardViewportPinTask?.cancel()
        if model.hasLaterMessages {
            model.loadLatestMessageWindow()
        }
        let conversationID = model.selectedConversationID
        let bottomAnchorID = currentConversationBottomAnchorID
        // The new sentinel can publish before this composite selection callback.
        // Preserve a concrete-tail handshake that already belongs to this exact
        // conversation/request/row revision; only obsolete work is cancelled.
        #if DEBUG
        navigationStressLog(
            "schedule return \(model.selectedConversation?.title ?? "?") "
                + "\(conversationID.uuidString.prefix(5)) req=\(model.conversationBottomReturnRequest) "
                + "messages=\(model.messages.count) drawer=\(model.isDrawerPresented)"
        )
        #endif
        guard !model.messages.isEmpty else {
            finishConversationReturnPositioning(for: conversationID)
            return
        }
        guard !isFreshConversationFollowSuppressed else {
            finishConversationReturnPositioning(for: conversationID)
            return
        }
        isUserScrollActive = false
        autoFollowEngaged = allowsConversationAutoFollow
        lastKnownNearBottom = true
        positioningConversationID = conversationID

        conversationReturnTask = Task { @MainActor in
            await Task.yield()
            guard !Task.isCancelled,
                  currentConversationBottomAnchorID == bottomAnchorID,
                  !isUserScrollActive,
                  !model.isDrawerPresented else { return }
            if let snapshot = latestConversationBottomAnchorFrame,
               snapshot.anchorID == bottomAnchorID {
                handleConversationBottomAnchorFrame(snapshot, using: scrollProxy)
            }
        }
    }

    private func finishConversationReturnPositioning(for conversationID: UUID) {
        guard model.selectedConversationID == conversationID else { return }
        ChatBottomTrace.log("CONVERSATION_RETURN_FINISH " + chatBottomTraceState)
        #if DEBUG
        navigationStressLog(
            "finish return \(model.selectedConversation?.title ?? "?") "
                + "\(conversationID.uuidString.prefix(5)) req=\(model.conversationBottomReturnRequest)"
        )
        #endif
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            if positioningConversationID == conversationID {
                positioningConversationID = nil
            }
            model.finishConversationBottomReturn(for: conversationID)
        }
        conversationReturnTask?.cancel()
        conversationReturnTask = nil
    }

    private func cancelConversationReturnPositioning() {
        ChatBottomTrace.log("CONVERSATION_RETURN_CANCEL " + chatBottomTraceState)
        conversationReturnTask?.cancel()
        conversationReturnTask = nil
        if let positioningConversationID {
            model.finishConversationBottomReturn(for: positioningConversationID)
        }
        if let targetID = model.conversationBottomReturnTargetID {
            model.finishConversationBottomReturn(for: targetID)
        }
        positioningConversationID = nil
    }

    private func dismissKeyboard() {
        UIApplication.shared.sendAction(
            #selector(UIResponder.resignFirstResponder),
            to: nil,
            from: nil,
            for: nil
        )
    }
}

private struct ChatHeader: View {
    @Environment(AppModel.self) private var model
    let onOpenDrawer: () -> Void
    var displayOnly = false

    var body: some View {
        let selecting = model.messageSelection != nil
        HStack(spacing: 10) {
            DrawerMenuButton(action: onOpenDrawer, displayOnly: displayOnly)
            if !selecting && model.preferences.showChatHeaderAssistantPill {
                CalendarPill(displayOnly: displayOnly)
            }

            Spacer(minLength: 8)
            if !selecting && !displayOnly {
                NewChatHeaderButton()
            } else {
                Color.clear
                    .frame(width: 50, height: 50)
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 8)
    }
}

private enum ChatHeaderMetrics {
    static let maximumReservedHeight: CGFloat = 48
    static let iconLineWidth: CGFloat = 1.8
}

// Share the original drawing between ordinary buttons and the display-only
// safe-area bar. A wrapping stack changes the two lines' pixel alignment.
private struct DrawerMenuLabel: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 8 - ChatHeaderMetrics.iconLineWidth) {
            Capsule()
                .frame(width: 21, height: ChatHeaderMetrics.iconLineWidth)
            Capsule()
                .frame(width: 13, height: ChatHeaderMetrics.iconLineWidth)
        }
        .foregroundStyle(.primary)
        .frame(width: 44, height: 44)
        .moccaInteractiveGlass(in: Circle())
        // Keep the proven generous tap target while making only the
        // visible glass control less dominant over the transcript.
        .frame(width: 50, height: 50)
        .contentShape(Circle())
    }
}

private struct DrawerMenuButton: View {
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let action: () -> Void
    var interactionOnly = false
    var displayOnly = false

    var body: some View {
        let selecting = model.messageSelection != nil
        let button = Button {
            if selecting {
                guard DrawerInlineActionTapGate.allowsAction else { return }
                model.messageSelection = nil
            } else {
                action()
            }
        } label: {
            if interactionOnly {
                Color.clear
                    .frame(width: 50, height: 50)
                    .contentShape(Circle())
            } else if selecting {
                Image(systemName: "xmark")
                    .font(.system(size: 19, weight: .medium))
                    .foregroundStyle(.primary)
                    .frame(width: 44, height: 44)
                    .moccaInteractiveGlass(in: Circle())
                    .frame(width: 50, height: 50)
                    .contentShape(Circle())
                    .transition(.symbolEffect)
            } else {
                DrawerMenuLabel()
            }
        }
        .buttonStyle(.plain)
        .animation(reduceMotion ? nil : .snappy(duration: 0.3), value: selecting)
        if displayOnly {
            // The system bar needs a real control even when the assistant pill is
            // hidden. Only the overlaid touch target exposes an accessible action.
            button
                .accessibilityRepresentation { EmptyView() }
                .accessibilityHidden(true)
        } else {
            button
                .accessibilityLabel(L10n.lookup(selecting ? "退出多选" : "打开聊天列表"))
                .accessibilityIdentifier(selecting ? "messageSelection.cancel" : "chat.openDrawer")
        }
    }
}

private struct ChatHeaderInteractionLayer: View {
    @Environment(AppModel.self) private var model
    let onOpenDrawer: () -> Void

    var body: some View {
        let selecting = model.messageSelection != nil
        HStack(spacing: 10) {
            DrawerMenuButton(action: onOpenDrawer, interactionOnly: true)

            if !selecting && model.preferences.showChatHeaderAssistantPill {
                CalendarPill(interactionOnly: true)
            }

            Spacer(minLength: 8)
            if !selecting {
                NewChatHeaderButton()
            } else {
                Color.clear.frame(width: 50, height: 50).allowsHitTesting(false)
            }
        }
        .accessibilityElement(children: .contain)
        .padding(.horizontal, 16)
        .padding(.top, 8)
    }
}

private struct RegisteredChatScrollHeader: ViewModifier {
    // On iOS 26.5, an empty safeAreaInset loses the fade behind the status bar.
    // Use the existing safeAreaBar layout only for that minor release on phones.
    private static let requiresPhoneSafeAreaBar: Bool = {
        let version = ProcessInfo.processInfo.operatingSystemVersion
        return version.majorVersion == 26 && version.minorVersion == 5
    }()

    @Environment(AppModel.self) private var model
    @Environment(\.usesSystemChatNavigation) private var usesSystemChatNavigation
    @Environment(\.usesVerticalChatToolbar) private var usesVerticalChatToolbar
    @Environment(\.usesOuterDisplaySidebarButton) private var usesOuterDisplaySidebarButton
    let topSafeAreaInset: CGFloat
    let onOpenDrawer: () -> Void

    @ViewBuilder
    func body(content: Content) -> some View {
        if usesSystemChatNavigation {
            content
        } else if #available(iOS 26.0, *),
                  UIDevice.current.userInterfaceIdiom == .phone,
                  !usesVerticalChatToolbar,
                  !Self.requiresPhoneSafeAreaBar {
            // Reserve the original transcript space. The independently interactive
            // header leaves the system's soft edge concentrated near the status bar.
            content
                .safeAreaInset(edge: .top, spacing: 0) {
                    Color.clear
                        .frame(height: min(topSafeAreaInset, ChatHeaderMetrics.maximumReservedHeight))
                        .allowsHitTesting(false)
                }
                .scrollEdgeEffectStyle(.soft, for: .top)
                .overlay(alignment: .topLeading) {
                    ChatHeader(onOpenDrawer: onOpenDrawer)
                        .padding(.top, topSafeAreaInset)
                }
        } else if #available(iOS 26.0, *) {
            content
                .safeAreaBar(edge: .top, spacing: 0) {
                    if !usesVerticalChatToolbar {
                        Color.clear
                            .frame(height: min(topSafeAreaInset, ChatHeaderMetrics.maximumReservedHeight))
                            .overlay(alignment: .top) {
                                ChatHeader(onOpenDrawer: onOpenDrawer, displayOnly: true)
                                    .padding(.top, topSafeAreaInset)
                                    .allowsHitTesting(false)
                                    .accessibilityHidden(true)
                            }
                    }
                }
                .scrollEdgeEffectStyle(.soft, for: .top)
                .overlay(alignment: .topLeading) {
                    if usesVerticalChatToolbar && model.messageSelection != nil {
                        DrawerMenuButton(action: onOpenDrawer)
                            .padding(.leading, 16)
                            .padding(.top, topSafeAreaInset + 8)
                    } else if usesVerticalChatToolbar {
                        HStack(spacing: 12) {
                            if !usesOuterDisplaySidebarButton {
                                DrawerMenuButton(action: onOpenDrawer)
                                    .accessibilityLabel(L10n.lookup("打开聊天列表"))
                            }
                            if model.preferences.showChatHeaderAssistantPill {
                                CalendarPill()
                                    .frame(maxWidth: 220)
                                    .fixedSize(horizontal: true, vertical: false)
                            }
                        }
                        .padding(.leading, usesOuterDisplaySidebarButton ? 16 : 20)
                        .padding(.top, usesOuterDisplaySidebarButton ? topSafeAreaInset + 8 : topSafeAreaInset)
                    } else {
                        ChatHeaderInteractionLayer(onOpenDrawer: onOpenDrawer)
                            .padding(.top, topSafeAreaInset)
                    }
                }
        } else {
            content.overlay(alignment: .top) {
                ChatHeader(onOpenDrawer: onOpenDrawer)
            }
        }
    }
}

/// The A3.1 open-corner bubble, drawn at toolbar size with a single stroke weight.
private struct NewChatHeaderSymbol: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.move(to: CGPoint(x: 13.2, y: 5.65))
        path.addLine(to: CGPoint(x: 7.8, y: 5.65))
        path.addCurve(to: CGPoint(x: 2.2, y: 11.25),
                      control1: CGPoint(x: 4.707, y: 5.65),
                      control2: CGPoint(x: 2.2, y: 8.157))
        path.addLine(to: CGPoint(x: 2.2, y: 14.35))
        path.addCurve(to: CGPoint(x: 4.65, y: 18.85),
                      control1: CGPoint(x: 2.2, y: 16.3),
                      control2: CGPoint(x: 3.12, y: 17.93))
        path.addCurve(to: CGPoint(x: 4.96, y: 19.53),
                      control1: CGPoint(x: 4.96, y: 19.04),
                      control2: CGPoint(x: 5.04, y: 19.2))
        path.addLine(to: CGPoint(x: 4.49, y: 21.99))
        path.addQuadCurve(to: CGPoint(x: 5.15, y: 22.45),
                          control: CGPoint(x: 4.34, y: 22.96))
        path.addLine(to: CGPoint(x: 8.2, y: 20.46))
        path.addCurve(to: CGPoint(x: 9.3, y: 20.1),
                      control1: CGPoint(x: 8.55, y: 20.22),
                      control2: CGPoint(x: 8.88, y: 20.1))
        path.addLine(to: CGPoint(x: 15.0, y: 20.1))
        path.addCurve(to: CGPoint(x: 20.6, y: 14.5),
                      control1: CGPoint(x: 18.093, y: 20.1),
                      control2: CGPoint(x: 20.6, y: 17.593))
        path.addLine(to: CGPoint(x: 20.6, y: 11.45))

        path.move(to: CGPoint(x: 15.9, y: 6.4))
        path.addLine(to: CGPoint(x: 21.75, y: 6.4))
        path.move(to: CGPoint(x: 18.825, y: 3.35))
        path.addLine(to: CGPoint(x: 18.825, y: 9.45))

        // Center the visible contour, including its tail and plus, in the glass circle.
        let bounds = path.boundingRect
        let centeredPath = path.applying(CGAffineTransform(
            translationX: 12 - bounds.midX, y: 12 - bounds.midY
        ))
        return centeredPath.applying(CGAffineTransform(translationX: rect.minX, y: rect.minY)
            .scaledBy(x: rect.width / 24, y: rect.height / 24))
    }
}

private struct NewChatHeaderButton: View {
    @Environment(AppModel.self) private var model

    private var title: String {
        model.selectedConversationIsGroupChat ? L10n.lookup("创建群聊") : L10n.lookup("新聊天")
    }

    var body: some View {
        if #available(iOS 26.0, *) {
            symbol
                .accessibilityHidden(true)
                .frame(width: 50, height: 50)
                .overlay {
                    NativeSymbolMenuButton(
                        symbol: nil, pointSize: 24, tintColor: .label,
                        accessibilityLabel: title, primaryAction: primaryAction,
                        onPresent: { model.performHaptic(.light) }
                    ) {
                        UIMenu(children: items.map { item in
                            UIAction(title: item.title, image: UIImage(systemName: item.icon)) { _ in
                                item.action()
                            }
                        })
                    }
                }
                .moccaInteractiveGlass(in: Circle().inset(by: 3))
                .contentShape(.interaction, Circle())
        } else {
            Button(action: primaryAction) {
                symbol
                    .frame(width: 44, height: 44)
                    .background(GlassSurface(shape: Circle()))
                    .contentShape(.contextMenuPreview, Circle())
                    .frame(width: 50, height: 50)
                    .contentShape(.interaction, Circle())
            }
            .buttonStyle(.plain)
            .contextMenu {
                ForEach(items, id: \.icon) { item in
                    Button(item.title, systemImage: item.icon, action: item.action)
                }
            }
            .accessibilityLabel(title)
        }
    }

    private var symbol: some View {
        NewChatHeaderSymbol()
            .stroke(style: StrokeStyle(lineWidth: ChatHeaderMetrics.iconLineWidth, lineCap: .round, lineJoin: .round))
            .frame(width: 24, height: 24)
            .foregroundStyle(Color.primary)
    }

    private struct Item {
        let title: String
        let icon: String
        let action: @MainActor () -> Void
    }

    private var items: [Item] {
        var result = [
            Item(title: L10n.lookup("新聊天"), icon: "plus.bubble", action: openNewConversation),
            Item(title: L10n.lookup("创建群聊"), icon: "person.2.badge.plus") { model.openNewGroupChatCreator() }
        ]
        if model.selectedConversationIsGroupChat {
            result.append(Item(title: L10n.lookup("编辑群聊成员"), icon: "person.2") { model.openGroupChatEditor() })
        }
        return result
    }

    private func primaryAction() {
        if model.selectedConversationIsGroupChat {
            model.openNewGroupChatCreator()
        } else {
            let previousConversationID = model.selectedConversationID
            openNewConversation()
            // Only an effective header tap gets feedback. Reusing another
            // empty chat counts; staying in this empty chat does not. Keep
            // the shared long-press menu action unchanged.
            if model.selectedConversationID != previousConversationID {
                model.performHaptic(.soft)
            }
        }
    }

    private func openNewConversation() {
        model.createConversation()
        SponsorEasterEggPersistence.armNextNewChat(for: model.selectedConversationID)
    }

}

private extension View {
    @ViewBuilder
    func observeTranscriptDrag<G: Gesture>(_ gesture: G) -> some View {
        if #available(iOS 18.0, *) {
            simultaneousGesture(gesture)
        } else {
            // On iOS 17 this outer gesture can win before UICollectionView starts a slow pan.
            // The existing native phase callbacks handle scroll ownership and idle promotion.
            self
        }
    }

    @ViewBuilder
    func messageNavigationPress(_ pressed: Bool, onFace: Bool) -> some View {
        // On iOS 17, animating a hosted UIControl's ancestor can cancel its pending touch-up.
        let animateOnlyFace = if #available(iOS 18.0, *) { false } else { true }
        if onFace == animateOnlyFace {
            scaleEffect(pressed ? 0.92 : 1)
                .opacity(pressed ? 0.72 : 1)
                .animation(.snappy(duration: 0.16, extraBounce: 0.04), value: pressed)
        } else {
            self
        }
    }
}

private func isVerticalScrollDrag(_ value: DragGesture.Value) -> Bool {
    abs(value.translation.height) > abs(value.translation.width) * 1.2
}

private struct MessageFramePreferenceKey: PreferenceKey {
    static let defaultValue: ConversationMessageFrameSnapshot? = nil

    static func reduce(
        value: inout ConversationMessageFrameSnapshot?,
        nextValue: () -> ConversationMessageFrameSnapshot?
    ) {
        guard let next = nextValue() else { return }
        guard value?.anchorID == next.anchorID,
              value?.layoutRequestID == next.layoutRequestID else {
            value = next
            return
        }
        var merged = value ?? next
        merged.frames.merge(next.frames, uniquingKeysWith: { _, new in new })
        value = merged
    }
}

private struct ConversationBottomAnchorFramePreferenceKey: PreferenceKey {
    static let defaultValue: ConversationBottomAnchorFrame? = nil

    static func reduce(
        value: inout ConversationBottomAnchorFrame?,
        nextValue: () -> ConversationBottomAnchorFrame?
    ) {
        value = nextValue() ?? value
    }
}

/// Owns the box and native scroll gate as one registration. A new host can
/// replace an older registration without briefly releasing the shared host.
@MainActor
private final class ChatScrollViewRegistration {
    private static var nextOrder: UInt64 = 0
    private let order: UInt64
    private(set) weak var scrollView: UIScrollView?
    private weak var box: WeakChatScrollViewBox?
    var onStatusBarScrollToTop: () -> Void = {}
    var onRelease: () -> Void = {}

    init() {
        Self.nextOrder &+= 1
        order = Self.nextOrder
    }

    func canAttach(to scrollView: UIScrollView, box: WeakChatScrollViewBox) -> Bool {
        canReplace(box.registration)
            && canReplace(DrawerNativeScrollGate.owner(for: scrollView, role: .chat))
    }

    private func canReplace(_ previous: ChatScrollViewRegistration?) -> Bool {
        guard let previous else { return true }
        return previous === self || previous.order < order
    }

    @discardableResult
    func attach(to scrollView: UIScrollView, box: WeakChatScrollViewBox) -> Bool {
        guard canAttach(to: scrollView, box: box) else { return false }
        let previousBoxOwner = box.registration
        let previousHostOwner = DrawerNativeScrollGate.owner(for: scrollView, role: .chat)
        if self.scrollView !== scrollView {
            release()
        } else if self.box !== box, self.box?.registration === self {
            self.box?.registration = nil
        }
        self.scrollView = scrollView
        self.box = box
        box.registration = self
        DrawerNativeScrollGate.register(scrollView, role: .chat, owner: self)
        if previousBoxOwner !== self { previousBoxOwner?.release() }
        if previousHostOwner !== self, previousHostOwner !== previousBoxOwner {
            previousHostOwner?.release()
        }
        return true
    }

    func requestStatusBarScrollToTop(from scrollView: UIScrollView) {
        guard self.scrollView === scrollView,
              box?.registration === self,
              DrawerNativeScrollGate.owner(for: scrollView, role: .chat) === self else { return }
        ChatBottomTrace.log(
            "STATUS_TOP_DELEGATE_REQUEST"
                + " offsetY=\(String(format: "%.2f", scrollView.contentOffset.y))"
                + " topY=\(String(format: "%.2f", -scrollView.adjustedContentInset.top))"
        )
        onStatusBarScrollToTop()
    }

    func release() {
        onRelease()
        if box?.registration === self { box?.registration = nil }
        if let scrollView {
            DrawerNativeScrollGate.unregister(scrollView, role: .chat, owner: self)
        }
        scrollView = nil
        box = nil
    }
}

private struct MessageNavigationPanel: View {
    let onTop: () -> Void
    let onPrevious: () -> Void
    let onNext: () -> Void
    let onBottom: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            navigationButton("chevron.up.2", label: L10n.lookup("滚动到顶部"), action: onTop)
            navigationButton("chevron.up", label: L10n.lookup("上一条用户消息"), action: onPrevious)
            navigationButton("chevron.down", label: L10n.lookup("下一条用户消息"), action: onNext)
            navigationButton("chevron.down.2", label: L10n.lookup("滚动到底部"), action: onBottom)
        }
    }

    private func navigationButton(
        _ systemName: String,
        label: String,
        action: @escaping () -> Void
    ) -> some View {
        MessageNavigationButton(
            systemName: systemName,
            label: label,
            action: action
        )
    }
}

private struct MessageNavigationButton: View {
    let systemName: String
    let label: String
    let action: () -> Void
    @State private var isPressed = false

    private static let missingDoubleChevrons = [
        "chevron.up.2": "chevron.up",
        "chevron.down.2": "chevron.down"
    ].filter { UIImage(systemName: $0.key) == nil }

    @ViewBuilder private var glyph: some View {
        if let single = Self.missingDoubleChevrons[systemName] {
            // Match the native 14-point double chevron using the system's own single glyph.
            ZStack {
                Image(systemName: single).offset(y: -3)
                Image(systemName: single).offset(y: 3)
            }
        } else {
            Image(systemName: systemName)
        }
    }

    var body: some View {
        ZStack {
            glyph
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(.primary)
                .frame(width: 34, height: 34)
                .background(.regularMaterial, in: Circle())
                .overlay(Circle().stroke(.primary.opacity(0.10), lineWidth: 0.7))
                .shadow(color: .black.opacity(0.08), radius: 7, y: 3)
                .accessibilityHidden(true)
                .messageNavigationPress(isPressed, onFace: true)

            // A native control above the transcript receives the first touch
            // even while the underlying UIScrollView is decelerating. The
            // action still enters requestMessageNavigation(), which owns the
            // existing tracking guard, inertia stop, and request tokens.
            MessageNavigationTapSurface(
                accessibilityLabel: label,
                action: action,
                onHighlightChanged: { highlighted in
                    isPressed = highlighted
                }
            )
            .frame(width: 44, height: 44)
        }
        .frame(width: 44, height: 44)
        .contentShape(Circle())
        .messageNavigationPress(isPressed, onFace: false)
    }
}

private struct QuickReturnToBottomButton: View {
    let action: () -> Void
    @State private var isPressed = false

    private var arrow: some View {
        Image(systemName: "arrow.down")
            .font(.system(size: 15, weight: .semibold))
            .foregroundStyle(.primary)
            .frame(width: 36, height: 36)
            .accessibilityHidden(true)
    }

    var body: some View {
        ZStack {
            if #available(iOS 26.0, *) {
                arrow.glassEffect(.regular, in: Circle())
            } else {
                arrow.background(Color(uiColor: .secondarySystemBackground), in: Circle())
                    .messageNavigationPress(isPressed, onFace: true)
            }

            MessageNavigationTapSurface(
                accessibilityLabel: L10n.lookup("回到最新消息"),
                action: action,
                onHighlightChanged: { highlighted in
                    isPressed = highlighted
                }
            )
            .frame(width: 44, height: 44)
        }
        .frame(width: 44, height: 44)
        .contentShape(Circle())
        .messageNavigationPress(isPressed, onFace: false)
    }
}

private struct MessageNavigationTapSurface: UIViewRepresentable {
    let accessibilityLabel: String
    let action: () -> Void
    let onHighlightChanged: (Bool) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(action: action, onHighlightChanged: onHighlightChanged)
    }

    func makeUIView(context: Context) -> MessageNavigationUIControl {
        let control = MessageNavigationUIControl()
        control.backgroundColor = .clear
        control.isOpaque = false
        control.isAccessibilityElement = true
        control.accessibilityTraits = .button
        control.accessibilityLabel = accessibilityLabel
        control.addTarget(
            context.coordinator,
            action: #selector(Coordinator.activate),
            for: .touchUpInside
        )
        control.onHighlightChanged = { highlighted in
            context.coordinator.highlightChanged(highlighted)
        }
        control.onAccessibilityActivate = {
            context.coordinator.activate()
        }
        return control
    }

    func updateUIView(_ uiView: MessageNavigationUIControl, context: Context) {
        context.coordinator.action = action
        context.coordinator.onHighlightChanged = onHighlightChanged
        uiView.accessibilityLabel = accessibilityLabel
    }

    static func dismantleUIView(_ uiView: MessageNavigationUIControl, coordinator: Coordinator) {
        uiView.removeTarget(
            coordinator,
            action: #selector(Coordinator.activate),
            for: .touchUpInside
        )
        uiView.onHighlightChanged = nil
        uiView.onAccessibilityActivate = nil
    }

    @MainActor
    final class Coordinator: NSObject {
        var action: () -> Void
        var onHighlightChanged: (Bool) -> Void

        init(
            action: @escaping () -> Void,
            onHighlightChanged: @escaping (Bool) -> Void
        ) {
            self.action = action
            self.onHighlightChanged = onHighlightChanged
        }

        @objc func activate() {
            action()
        }

        func highlightChanged(_ highlighted: Bool) {
            onHighlightChanged(highlighted)
        }
    }
}

private final class MessageNavigationUIControl: UIControl {
    var onHighlightChanged: ((Bool) -> Void)?
    var onAccessibilityActivate: (() -> Void)?

    override var isHighlighted: Bool {
        didSet {
            guard oldValue != isHighlighted else { return }
            onHighlightChanged?(isHighlighted)
        }
    }

    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        guard super.point(inside: point, with: event), !bounds.isEmpty else { return false }
        let radius = min(bounds.width, bounds.height) / 2
        let dx = point.x - bounds.midX
        let dy = point.y - bounds.midY
        return dx * dx + dy * dy <= radius * radius
    }

    override func accessibilityActivate() -> Bool {
        onAccessibilityActivate?()
        return true
    }
}

private struct ChatNativeScrollGeometrySnapshot: Equatable {
    let anchorID: ConversationBottomAnchorID
    let contentHeight: CGFloat
    let bottomBoundaryY: CGFloat
    let viewportHeight: CGFloat
    let signedDistanceFromBottom: CGFloat
    let bottomOffsetY: CGFloat
    let isAtBottom: Bool
    let isNearBottom: Bool

    static func == (
        lhs: ChatNativeScrollGeometrySnapshot,
        rhs: ChatNativeScrollGeometrySnapshot
    ) -> Bool {
        // Preserve clean 4708's action trigger surface. contentHeight and
        // bottomOffsetY are payloads used only after one of the original six
        // observed fields changes; they must not create additional callbacks.
        lhs.anchorID == rhs.anchorID
            && lhs.bottomBoundaryY == rhs.bottomBoundaryY
            && lhs.viewportHeight == rhs.viewportHeight
            && lhs.signedDistanceFromBottom == rhs.signedDistanceFromBottom
            && lhs.isAtBottom == rhs.isAtBottom
            && lhs.isNearBottom == rhs.isNearBottom
    }
}

/// Resolve observable policy in this small view's dependency scope. Native
/// geometry callbacks receive ordinary values, as they did before scroll-state
/// isolation, rather than repeatedly projecting messages during layout/touch.
private struct ChatNativeBottomPositionObserver: ViewModifier {
    let scrollInteraction: ChatScrollInteractionState
    let shouldPinToBottomAccess: @MainActor () -> Bool
    let shouldPauseStreamingFollowOnUserTouchAccess: @MainActor () -> Bool
    let modifier: ChatNativeBottomPositionModifier

    private var resolvedModifier: ChatNativeBottomPositionModifier {
        // UIKit ownership can return early during a pan. Stay subscribed to
        // both flags so its completion resolves a fresh policy as well.
        _ = scrollInteraction.isUserScrollActive
        _ = scrollInteraction.autoFollowEngaged
        var resolved = modifier
        resolved.shouldPinToBottom = shouldPinToBottomAccess()
        resolved.shouldPauseStreamingFollowOnUserTouch =
            shouldPauseStreamingFollowOnUserTouchAccess()
        return resolved
    }

    func body(content: Content) -> some View {
        content.modifier(resolvedModifier)
    }
}

private struct ChatNativeBottomPositionModifier: ViewModifier {
    let nativeDriver: NativeChatScrollDriver
    let conversationID: UUID
    let request: Int
    let bottomAnchorID: ConversationBottomAnchorID
    let edgeRearmRequest: Int
    let sendExactBottomHandoffRequest: Int
    let contentReadyAnchorID: ConversationBottomAnchorID?
    let keyboardRequest: Int
    let keyboardBottomFollowIntent: Bool
    let keyboardDismissalRequest: Int?
    let keyboardIsPresented: Bool
    let pendingSendRequestID: UUID?
    let keyboardMotionSource: ComposerKeyboardMotionSource
    let scrollViewBox: WeakChatScrollViewBox
    // The observer fills these before attaching this stateful modifier.
    var shouldPinToBottom: Bool
    let allowsAutomaticBottomFollow: Bool
    let isOrdinaryConversationReturn: Bool
    let messageReplacementReleaseID: UUID?
    let onMessageReplacementPositionReleased: (ConversationBottomAnchorID, UUID) -> Void
    var shouldPauseStreamingFollowOnUserTouch: Bool
    let automaticReasoningCollapseOwnerID:
        AutomaticReasoningCollapseOwnerID?
    let automaticReasoningCollapseOwnerLifecycle: UInt64
    let automaticReasoningCollapseRearmRequest:
        AutomaticReasoningCollapseRearmRequest?
    let messageTargetReleaseID: UUID?
    let edgeNavigationReleaseID: EdgeNavigationNativeReleaseID?
    let edgeNavigationSequence: Int?
    let onEdgeNavigationUserTouch: (ConversationBottomAnchorID, Int) -> Bool
    let sendPositionReleaseID: SendPositionNativeReleaseID?
    let onBottomStateChanged: (ConversationBottomAnchorID, Bool, Bool) -> Void
    let onAutomaticReasoningCollapseGeometry:
        (
            AutomaticReasoningCollapseGeometryChange,
            (AutomaticReasoningCollapseOwnerID) -> Void
        )
            -> AutomaticReasoningCollapseGeometryDisposition
    let onAutomaticReasoningCollapseBottomRearmed:
        (AutomaticReasoningCollapseOwnerID) -> Void
    let onScrollMotionChanged: (ConversationBottomAnchorID, NativeChatScrollPhase, Bool, Bool) -> Void
    let onScrollPhaseActivityChanged: (ConversationBottomAnchorID, Bool, Bool, Bool) -> Void
    let onSystemScrollToTopStarted: (ConversationBottomAnchorID) -> Void
    let onMessageTargetPositionReleased: (ConversationBottomAnchorID, UUID) -> Void
    let onEdgeNavigationPositionReleased:
        (ConversationBottomAnchorID, EdgeNavigationNativeReleaseID) -> Void
    let onSendPositionReleased:
        (ConversationBottomAnchorID, SendPositionNativeReleaseID) -> Void
    // The modifier is scoped to one conversation surface. Later return requests
    // and message revisions must retain the baseline's explicit positioning.
    @State private var initialBottomAnchorID: ConversationBottomAnchorID?
    // Distance is read by scroll-phase and keyboard callbacks, not rendering.
    // Keep samples current without publishing every change as view state.
    @MainActor
    private final class BottomDistanceMeasurement {
        var signedDistanceFromBottom = CGFloat.infinity
        var nativePreviousSnapshot: ChatNativeScrollGeometrySnapshot?
        var nativePublicationID: AnyHashable?
        // The shared driver/registration may move to a newer conversation
        // before this modifier disappears. Only this concrete host is ours.
        weak var keyboardMotionScrollView: UIScrollView?
        // UIKit layout can deliver before SwiftUI has finished its update.
        // Animation bookkeeping must not publish view state from that stack.
        var keyboardAnimationDeadline = Date.distantPast
        var keyboardCompletionTask: Task<Void, Never>?
        var keyboardMotionTargetY: CGFloat?
        var keyboardMotionComposerClearance: CGFloat?
        var keyboardMotionAnimator: UIViewPropertyAnimator?
        weak var keyboardAnimatorScrollView: UIScrollView?
        var preservedSendRequestID: UUID?
        weak var synchronousViewportScrollView: UIScrollView?
        var synchronousViewportPublication: AnyHashable?
        var synchronousViewportHeight: CGFloat?
    }
    @State private var bottomDistanceMeasurement = BottomDistanceMeasurement()
    @State private var consumedSendExactBottomHandoffRequest = 0
    private var keyboardViewportAnimationDeadline: Date {
        get { bottomDistanceMeasurement.keyboardAnimationDeadline }
        nonmutating set { bottomDistanceMeasurement.keyboardAnimationDeadline = newValue }
    }
    private var keyboardViewportCompletionTask: Task<Void, Never>? {
        get { bottomDistanceMeasurement.keyboardCompletionTask }
        nonmutating set { bottomDistanceMeasurement.keyboardCompletionTask = newValue }
    }
    @State private var releasedMessageTargetRequestID: UUID?
    @State private var messageTargetReleaseAckTask: Task<Void, Never>?
    @State private var releasedEdgeNavigationID: EdgeNavigationNativeReleaseID?
    @State private var edgeNavigationReleaseAckTask: Task<Void, Never>?
    @State private var releasedSendPositionID: SendPositionNativeReleaseID?
    @State private var sendPositionReleaseAckTask: Task<Void, Never>?
    @State private var sendPositionAnimationAckID: SendPositionNativeReleaseID?
    @State private var isSystemScrollToTopAnimation = false
    @State private var ownsStreamingFollowTouchPause = false
    @State private var locallyClaimedAutomaticReasoningCollapseOwnerID:
        AutomaticReasoningCollapseOwnerID?

    // Root state is a value-propagation turn behind the synchronous geometry
    // callback. The local latch closes that gap; the monotonic lifecycle value
    // clears it even when root admits and releases quickly enough for its
    // external optional owner to coalesce nil -> nil.
    private var hasAutomaticReasoningCollapseClaim: Bool {
        if automaticReasoningCollapseOwnerID?.anchorID == bottomAnchorID {
            return true
        }
        if locallyClaimedAutomaticReasoningCollapseOwnerID?.anchorID
            == bottomAnchorID {
            return true
        }
        return false
    }

    private var positionIsUserOwned: Bool {
        nativeDriver.positionIsUserOwned
    }

    private var ownsCurrentSendViewportPreservation: Bool {
        guard let pendingSendRequestID,
              bottomDistanceMeasurement.preservedSendRequestID == pendingSendRequestID,
              Date() < keyboardViewportAnimationDeadline,
              bottomDistanceMeasurement.keyboardMotionScrollView === nativeDriver.scrollView,
              let publication = bottomDistanceMeasurement.synchronousViewportPublication?.base
                as? NativeChatPublicationID else { return false }
        return publication.anchorID == bottomAnchorID
    }

    private var positionIsBottomPinned: Bool {
        nativeDriver.positionIsBottomPinned
    }

    private var isMovingToBottom: Bool {
        positionIsBottomPinned && nativeDriver.hasActiveScrollCommand
    }

    private var positionHasNoStoredTarget: Bool {
        !nativeDriver.positionIsUserOwned
            && !nativeDriver.positionIsBottomPinned
            && !nativeDriver.positionHasExplicitTarget
    }

    private func releaseSemanticPosition(userOwned: Bool) {
        nativeDriver.releasePosition(userOwned: userOwned)
    }

    private func pinSemanticBottom() {
        nativeDriver.pinToBottom()
        if !allowsAutomaticBottomFollow {
            // Entry may own one exact landing even when automatic following is
            // disabled. Retain that offset without a persistent growth target.
            nativeDriver.releasePosition()
        }
    }

    private func finishInitialBottomPositioningIfReady() {
        guard contentReadyAnchorID == bottomAnchorID,
              let publication = nativeDriver.latestGeometry?.publicationID.base
                as? NativeChatPublicationID,
              publication.anchorID == bottomAnchorID else { return }
        // The driver consumes only its bootstrap owner. A send/navigation
        // command or user release has already revoked that owner and is safe.
        nativeDriver.finishInitialBottomPositioning(
            keepBottomPinned: shouldPinToBottom && allowsAutomaticBottomFollow
        )
    }

    private var chatBottomTracePosition: String {
        "conv=\(ChatBottomTrace.shortID(conversationID)) req=\(request)"
            + " positionUser=\(positionIsUserOwned)"
            + " positionEdge=\(positionIsBottomPinned ? "bottom" : "nil")"
            + " positionID=\(nativeDriver.positionHasExplicitTarget ? "native" : "nil")"
            + " pointY=native"
            + " shouldPin=\(shouldPinToBottom)"
            + " ready=\(contentReadyAnchorID == bottomAnchorID)"
            + " collapseClaim=\(hasAutomaticReasoningCollapseClaim)"
            + " collapseLifecycle=\(automaticReasoningCollapseOwnerLifecycle)"
            + " edgeReq=\(edgeRearmRequest)"
            + " sendHandoffReq=\(sendExactBottomHandoffRequest)"
            + " keyboardReq=\(keyboardRequest)"
    }

    func body(content: Content) -> some View {
        let positionedContent = content
            .task(id: messageReplacementReleaseID) { @MainActor in
                guard let requestID = messageReplacementReleaseID else { return }
                let sourceAnchorID = bottomAnchorID
                cancelKeyboardViewportMotion()
                var transaction = Transaction()
                transaction.disablesAnimations = true
                withTransaction(transaction) {
                    releaseSemanticPosition(userOwned: true)
                }
                // Commit the released position before changing the transcript.
                // This is a lifecycle handoff, not a timed geometry retry.
                await awaitNextMainQueueTurn()
                guard !Task.isCancelled else { return }
                ChatBottomTrace.log(
                    "MESSAGE_REPLACEMENT_NATIVE_RELEASE request=\(ChatBottomTrace.shortID(requestID)) "
                        + chatBottomTracePosition
                )
                onMessageReplacementPositionReleased(sourceAnchorID, requestID)
            }
        let lifecycleObservedContent = addLifecycleObservers(
            to: positionedContent
        )
        let geometryObservedContent = addGeometryObserver(
            to: lifecycleObservedContent
        )
        return addScrollPhaseObserver(to: geometryObservedContent)
    }

    private func addLifecycleObservers<ObservedContent: View>(
        to content: ObservedContent
    ) -> some View {
        content
            .onAppear {
                ChatBottomTrace.log("MOD_APPEAR " + chatBottomTracePosition)
                if initialBottomAnchorID == nil {
                    initialBottomAnchorID = bottomAnchorID
                }
                // The request counter is owned by ChatView while this modifier
                // is recreated per conversation. Establish the current value
                // as this instance's baseline so an older conversation's
                // unified-send token cannot be mistaken for a new handoff.
                consumedSendExactBottomHandoffRequest =
                    sendExactBottomHandoffRequest
                finishInitialBottomPositioningIfReady()
                if let messageTargetReleaseID {
                    releaseBottomPosition(for: messageTargetReleaseID)
                }
                if let edgeNavigationReleaseID {
                    releaseBottomPosition(for: edgeNavigationReleaseID)
                }
                if let sendPositionReleaseID {
                    releaseBottomPosition(for: sendPositionReleaseID)
                }
                guard shouldPinToBottom,
                      contentReadyAnchorID == bottomAnchorID,
                      !hasAutomaticReasoningCollapseClaim else { return }
                guard !canReuseInitialBottomOffset() else { return }
                ChatBottomTrace.log("READY_PIN source=appear before " + chatBottomTracePosition)
                pinToBottom(source: "readyAppear")
                ChatBottomTrace.log("READY_PIN source=appear after " + chatBottomTracePosition)
            }
            .onDisappear {
                cancelKeyboardViewportMotion()
                messageTargetReleaseAckTask?.cancel()
                messageTargetReleaseAckTask = nil
                edgeNavigationReleaseAckTask?.cancel()
                edgeNavigationReleaseAckTask = nil
                sendPositionReleaseAckTask?.cancel()
                sendPositionReleaseAckTask = nil
                releasedEdgeNavigationID = nil
                releasedSendPositionID = nil
                keyboardViewportAnimationDeadline = .distantPast
                locallyClaimedAutomaticReasoningCollapseOwnerID = nil
            }
            .onChange(of: bottomAnchorID) { _, _ in
                // A synchronous layout can already have installed this new
                // publication's send motion before the observer is delivered.
                if !ownsCurrentSendViewportPreservation { cancelKeyboardViewportMotion() }
                locallyClaimedAutomaticReasoningCollapseOwnerID = nil
                ownsStreamingFollowTouchPause = false
            }
            .onChange(of: pendingSendRequestID) { _, requestID in
                if let owner = bottomDistanceMeasurement.preservedSendRequestID,
                   owner != requestID { cancelKeyboardViewportMotion() }
            }
            .onChange(of: automaticReasoningCollapseOwnerID) { oldOwnerID, newOwnerID in
                if newOwnerID?.anchorID == bottomAnchorID {
                    locallyClaimedAutomaticReasoningCollapseOwnerID = newOwnerID
                } else if oldOwnerID?.anchorID == bottomAnchorID {
                    locallyClaimedAutomaticReasoningCollapseOwnerID = nil
                }
            }
            .onChange(of: automaticReasoningCollapseOwnerLifecycle) { _, _ in
                if automaticReasoningCollapseOwnerID?.anchorID == bottomAnchorID {
                    locallyClaimedAutomaticReasoningCollapseOwnerID =
                        automaticReasoningCollapseOwnerID
                } else {
                    locallyClaimedAutomaticReasoningCollapseOwnerID = nil
                }
            }
            .onChange(of: shouldPinToBottom) { _, shouldPin in
                ChatBottomTrace.log("SHOULD_PIN_CHANGE value=\(shouldPin) " + chatBottomTracePosition)
                if !shouldPin {
                    if !ownsCurrentSendViewportPreservation { cancelKeyboardViewportMotion() }
                    locallyClaimedAutomaticReasoningCollapseOwnerID = nil
                }
                let hasNewExactSendHandoff =
                    consumedSendExactBottomHandoffRequest
                        != sendExactBottomHandoffRequest
                if hasNewExactSendHandoff {
                    // Consume the generation even when readiness arrives in the
                    // next callback. Otherwise a later ordinary send can mistake
                    // this old unified handoff for its own semantic re-arm.
                    consumedSendExactBottomHandoffRequest =
                        sendExactBottomHandoffRequest
                }
                guard shouldPin,
                      contentReadyAnchorID == bottomAnchorID,
                      !hasAutomaticReasoningCollapseClaim else { return }
                if hasNewExactSendHandoff {
                    // This generation is emitted only after the concrete send
                    // tail and the underlying UIScrollView are both strictly
                    // exact with no touch or inertia. SwiftUI's geometry can
                    // lag that native fact by one frame, so it must not veto
                    // the already-authorized handoff and add a visible reset.
                    // The keyboard animator released the native edge while
                    // it owned the viewport. Exact landing authorizes restoring
                    // that edge, without issuing another offset or animation.
                    nativeDriver.armBottomPin()
                    ChatBottomTrace.log(
                        "SHOULD_PIN_REARM reason=exactSendHandoff "
                            + chatBottomTracePosition
                    )
                    return
                }
                guard !canReuseInitialBottomOffset() else { return }
                guard !resumeKeyboardViewportMotionIfNeeded() else { return }
                pinToBottom(source: "shouldPinChange")
                ChatBottomTrace.log("SHOULD_PIN_APPLIED " + chatBottomTracePosition)
            }
            .onChange(of: messageTargetReleaseID) { _, requestID in
                locallyClaimedAutomaticReasoningCollapseOwnerID = nil
                guard let requestID else {
                    messageTargetReleaseAckTask?.cancel()
                    messageTargetReleaseAckTask = nil
                    releasedMessageTargetRequestID = nil
                    return
                }
                releaseBottomPosition(for: requestID)
            }
            .onChange(of: edgeNavigationReleaseID) { _, releaseID in
                guard let releaseID else {
                    edgeNavigationReleaseAckTask?.cancel()
                    edgeNavigationReleaseAckTask = nil
                    releasedEdgeNavigationID = nil
                    return
                }
                releaseBottomPosition(for: releaseID)
            }
            .onChange(of: edgeNavigationSequence) { oldSequence, newSequence in
                // A drawer/tap cancellation can finish without a native touch
                // phase. Drop the stored target as ownership ends. A successful
                // bottom landing keeps its existing follow handoff.
                guard oldSequence != nil, newSequence == nil,
                      !shouldPinToBottom else { return }
                releaseInterruptedEdgeNavigationPosition()
            }
            .onChange(of: sendPositionReleaseID) { _, releaseID in
                guard let releaseID else {
                    sendPositionReleaseAckTask?.cancel()
                    sendPositionReleaseAckTask = nil
                    releasedSendPositionID = nil
                    return
                }
                releaseBottomPosition(for: releaseID)
            }
            .onChange(of: automaticReasoningCollapseRearmRequest) {
                _,
                rearmRequest in
                guard let rearmRequest else { return }
                guard rearmRequest.ownerID.anchorID == bottomAnchorID,
                      automaticReasoningCollapseOwnerID
                        == rearmRequest.ownerID,
                      shouldPinToBottom,
                      contentReadyAnchorID == bottomAnchorID else {
                    ChatBottomTrace.log(
                        "REASONING_COLLAPSE_REARM_IGNORED"
                            + " generation=\(rearmRequest.ownerID.generation)"
                            + " attempt=\(rearmRequest.attempt) "
                            + chatBottomTracePosition
                    )
                    return
                }
                resetToBottom(source: "automaticReasoningCollapseRearm")
                onAutomaticReasoningCollapseBottomRearmed(
                    rearmRequest.ownerID
                )
                ChatBottomTrace.log(
                    "REASONING_COLLAPSE_REARM_APPLIED"
                        + " generation=\(rearmRequest.ownerID.generation)"
                        + " attempt=\(rearmRequest.attempt) "
                        + chatBottomTracePosition
                )
            }
            .onChange(of: edgeRearmRequest) { oldRequest, newRequest in
                ChatBottomTrace.log(
                    "EDGE_REARM_OBSERVED old=\(oldRequest) new=\(newRequest) before "
                        + chatBottomTracePosition
                )
                guard shouldPinToBottom,
                      contentReadyAnchorID == bottomAnchorID,
                      !hasAutomaticReasoningCollapseClaim else {
                    ChatBottomTrace.log("EDGE_REARM_REJECTED " + chatBottomTracePosition)
                    return
                }
                // User motion has already settled at the exact bottom, so
                // replacing the position restores persistent edge semantics
                // without moving the content or changing scroll physics.
                resetToBottom(source: "edgeRearm")
                ChatBottomTrace.log("EDGE_REARM_APPLIED after " + chatBottomTracePosition)
            }
            .onChange(of: contentReadyAnchorID) { _, readyAnchorID in
                finishInitialBottomPositioningIfReady()
                if ChatBottomTrace.enabled {
                    let readyDescription = readyAnchorID.map {
                        "conv=\(ChatBottomTrace.shortID($0.positionRequest.conversationID))"
                            + "/\($0.positionRequest.request) rows=\($0.messageIDs.count)"
                    } ?? "nil"
                    ChatBottomTrace.log(
                        "CONTENT_READY_CHANGE value=\(readyDescription) before "
                            + chatBottomTracePosition
                    )
                }
                guard shouldPinToBottom,
                      readyAnchorID == bottomAnchorID,
                      !hasAutomaticReasoningCollapseClaim else {
                    ChatBottomTrace.log("READY_PIN_REJECTED " + chatBottomTracePosition)
                    return
                }
                guard !canReuseInitialBottomOffset() else { return }
                // Readiness is the exact conversation/request value reported by
                // its laid-out sentinel and concrete tail. Replace the semantic
                // position identity for this row revision so a large content
                // shrink cannot retain the deleted tail's absolute offset.
                ChatBottomTrace.log("READY_PIN source=contentReady before " + chatBottomTracePosition)
                resetToBottom(source: "contentReady")
                ChatBottomTrace.log("READY_PIN source=contentReady after " + chatBottomTracePosition)
            }
            .onChange(of: keyboardRequest) { oldRequest, newRequest in
                locallyClaimedAutomaticReasoningCollapseOwnerID = nil
                ChatBottomTrace.log(
                    "KEYBOARD_RESET_OBSERVED old=\(oldRequest) new=\(newRequest) before "
                        + chatBottomTracePosition
                )
                guard shouldPinToBottom,
                      contentReadyAnchorID == bottomAnchorID else {
                    ChatBottomTrace.log("KEYBOARD_RESET_REJECTED " + chatBottomTracePosition)
                    return
                }
                guard keyboardDismissalRequest != newRequest else {
                    // The viewport-expansion geometry callback owns the visible
                    // keyboard-dismissal motion. Replacing its animated edge
                    // with a disabled reset here would snap straight to the
                    // final offset before the keyboard has moved.
                    ChatBottomTrace.log(
                        "KEYBOARD_RESET_DEFERRED reason=dismissalAnimation "
                            + chatBottomTracePosition
                    )
                    return
                }
                guard !resumeKeyboardViewportMotionIfNeeded() else { return }
                guard Date() >= keyboardViewportAnimationDeadline,
                      positionIsUserOwned || !positionIsBottomPinned else {
                    // An already armed edge includes a running viewport
                    // animation. Replacing it here would cancel that motion.
                    return
                }
                // Recreate edge identity only for a keyboard transition.
                // Ordinary drag/deceleration/tap interactions keep their
                // user-owned native position and physical feel.
                resetToBottom(source: "keyboardRequest")
                ChatBottomTrace.log("KEYBOARD_RESET_APPLIED after " + chatBottomTracePosition)
            }
    }

    private func addGeometryObserver<ObservedContent: View>(
        to content: ObservedContent
    ) -> some View {
        content
            .onReceive(nativeDriver.viewportLayoutEvents) { change in
                receiveSynchronousViewportLayout(change)
            }
            .onReceive(nativeDriver.geometryEvents) { geometry in
                receiveNativeGeometry(geometry)
            }
            .onAppear {
                if let geometry = nativeDriver.latestGeometry {
                    receiveNativeGeometry(geometry)
                }
            }
    }

    private func receiveSynchronousViewportLayout(_ change: NativeChatViewportLayoutChange) {
        guard change.current.size.height > 100, change.current.size.width > 0,
              change.scrollView.window != nil,
              change.scrollView === nativeDriver.scrollView,
              change.scrollView === scrollViewBox.scrollView,
              let publication = change.publicationID.base as? NativeChatPublicationID,
              publication.anchorID == bottomAnchorID,
              change.sessionID == AnyHashable(conversationID),
              !isSystemScrollToTopAnimation, !hasAutomaticReasoningCollapseClaim,
              !nativeDriver.hasActiveScrollCommand,
              !change.scrollView.isDragging, !change.scrollView.isDecelerating else { return }
        let active = Date() < keyboardViewportAnimationDeadline
            && bottomDistanceMeasurement.keyboardMotionScrollView === change.scrollView
        // Root's intent and the deadline can expire before this motion's
        // completion. Hand the next resize to its still-pending native owner
        // before the old completion pins a stale offset. Real drag/cancellation
        // and completion clear that owner and cannot enter this handoff.
        let hasPendingKeyboardHandoff = bottomDistanceMeasurement.keyboardMotionScrollView === change.scrollView
            && keyboardViewportCompletionTask != nil
        // The native viewport extends through safe areas. Keyboard avoidance
        // changes its readable height through insets, not necessarily bounds.
        let resized = change.previous.viewportHeight > 100
            && abs(change.current.viewportHeight - change.previous.viewportHeight) > 80
        let retargetsReadingEdit = !resized && change.composerTranscriptLift && hasPendingKeyboardHandoff
            && bottomDistanceMeasurement.preservedSendRequestID == nil
            && bottomDistanceMeasurement.keyboardMotionTargetY.map { abs($0 - change.previous.offset.y) <= 1 } == true
        if let offset = change.readingKeyboardOffset, pendingSendRequestID == nil,
           resized || retargetsReadingEdit || (keyboardIsPresented && change.previous.insets.bottom != change.current.insets.bottom) {
            // The keyboard can reveal a previously visible reply without
            // handing subsequent streaming updates to the bottom follower.
            animateBottomForKeyboardViewportChange(
                bottomOffsetY: offset,
                previousOffsetY: change.presentedOffsetBeforeLayout ?? change.previous.offset.y,
                isRetargeting: retargetsReadingEdit,
                synchronousLayout: true, synchronousPublicationID: change.publicationID,
                preservingReadingPosition: true
            )
            return
        }
        let preservesSendViewport = pendingSendRequestID != nil
            && ((resized && keyboardIsPresented
                    && change.current.viewportHeight > change.previous.viewportHeight
                    && abs(change.current.size.width - change.previous.size.width) <= 0.5)
                || (active && bottomDistanceMeasurement.preservedSendRequestID == pendingSendRequestID
                    && bottomDistanceMeasurement.synchronousViewportPublication == change.publicationID))
        guard preservesSendViewport || (
            nativeDriver.latestGeometry?.publicationID == change.publicationID
                && nativeDriver.latestGeometry?.sessionID == change.sessionID
                && shouldPinToBottom && contentReadyAnchorID == bottomAnchorID
                && (!positionIsUserOwned || active || hasPendingKeyboardHandoff)
        ) else { return }
        guard resized || (active && abs(change.current.bottomOffsetY - change.previous.bottomOffsetY) > 0.5) else { return }
        // Sending has its own later row placement. During keyboard dismissal,
        // retain the current reading offset; animate only a necessary clamp
        // into the expanded viewport's legal range. New rows must not turn
        // this into an automatic trip to their estimated bottom.
        let targetOffset = preservesSendViewport
            ? min(change.current.bottomOffsetY, max(-change.current.insets.top, change.previous.offset.y))
            : change.current.bottomOffsetY
        let contentOnlyChange = change.previous.size == change.current.size
            && change.previous.insets == change.current.insets
        let previousComposerClearance = bottomDistanceMeasurement.keyboardMotionComposerClearance
            ?? change.previous.composerBottomClearance
        if active, pendingSendRequestID == nil, contentOnlyChange, !change.composerTranscriptLift,
           abs(change.current.composerBottomClearance - previousComposerClearance) > 0.5,
           !keyboardMotionSource.inputPositionIsSettled(
               in: change.scrollView, conversationID: conversationID
           ) {
            // Non-edit geometry corrections keep the current keyboard base.
            // A real edited-height publication falls through to the keyboard
            // owner's retarget below, continuing from its visible position
            // within the existing deadline. It must not start a separate
            // per-cell lift while that owner is active.
            bottomDistanceMeasurement.keyboardMotionTargetY = targetOffset
            bottomDistanceMeasurement.keyboardMotionComposerClearance = change.current.composerBottomClearance
            UIView.performWithoutAnimation {
                change.scrollView.setContentOffset(
                    CGPoint(x: change.scrollView.contentOffset.x, y: targetOffset), animated: false
                )
            }
            ChatBottomTrace.log(
                "SCROLL_COMMAND source=native.composerHeightDuringKeyboard"
                    + " clearanceDelta=\(change.current.composerBottomClearance - previousComposerClearance)"
                    + " targetY=\(String(format: "%.2f", targetOffset)) "
                    + chatBottomTracePosition
            )
            return
        }
        // No Root business callback or SwiftUI state write is allowed here.
        // Install the original UIKit animation before this layout is displayed,
        // so its interim content-offset clamp never becomes a separate frame.
        let handled = animateBottomForKeyboardViewportChange(
            bottomOffsetY: targetOffset,
            previousOffsetY: change.presentedOffsetBeforeLayout ?? change.previous.offset.y,
            isRetargeting: !resized && active,
            synchronousLayout: true,
            synchronousPublicationID: change.publicationID,
            isContentOnlyRetarget: contentOnlyChange,
            preservingSendRequestID: preservesSendViewport ? pendingSendRequestID : nil
        )
        if handled, bottomDistanceMeasurement.keyboardMotionScrollView === change.scrollView {
            bottomDistanceMeasurement.keyboardMotionComposerClearance = change.current.composerBottomClearance
        }
        if handled, resized {
            bottomDistanceMeasurement.synchronousViewportScrollView = change.scrollView
            bottomDistanceMeasurement.synchronousViewportPublication = change.publicationID
            bottomDistanceMeasurement.synchronousViewportHeight = change.current.viewportHeight
        }
    }

    private func receiveNativeGeometry(_ geometry: NativeChatScrollGeometry) {
        guard let publication = geometry.publicationID.base as? NativeChatPublicationID,
              publication.anchorID == bottomAnchorID else { return }
        let bottomBoundaryY = geometry.contentSize.height + geometry.contentInsets.bottom
        let signedDistance = bottomBoundaryY - geometry.visibleRect.maxY
        let snapshot = ChatNativeScrollGeometrySnapshot(
            anchorID: bottomAnchorID,
            contentHeight: geometry.contentSize.height,
            bottomBoundaryY: bottomBoundaryY,
            viewportHeight: max(0, geometry.containerSize.height
                - geometry.contentInsets.top - geometry.contentInsets.bottom),
            signedDistanceFromBottom: signedDistance,
            bottomOffsetY: geometry.contentOffset.y + signedDistance,
            isAtBottom: abs(signedDistance) <= 2,
            isNearBottom: signedDistance <= 56
        )
        let samePublication = bottomDistanceMeasurement.nativePublicationID == geometry.publicationID
        let previous = samePublication ? bottomDistanceMeasurement.nativePreviousSnapshot : nil
        guard previous != snapshot else { return }
        // Record before delivery: native offset writes can synchronously publish geometry.
        bottomDistanceMeasurement.nativePublicationID = geometry.publicationID
        bottomDistanceMeasurement.nativePreviousSnapshot = snapshot
        finishInitialBottomPositioningIfReady()
        handleGeometryChange(from: previous ?? snapshot, to: snapshot)
    }

    private func handleGeometryChange(
        from previousSnapshot: ChatNativeScrollGeometrySnapshot,
        to snapshot: ChatNativeScrollGeometrySnapshot
    ) {
        bottomDistanceMeasurement.signedDistanceFromBottom = snapshot.signedDistanceFromBottom
        onBottomStateChanged(
            snapshot.anchorID,
            snapshot.isAtBottom,
            snapshot.isNearBottom
        )
        guard shouldPinToBottom,
              contentReadyAnchorID == bottomAnchorID,
              !isSystemScrollToTopAnimation else { return }
        if hasAutomaticReasoningCollapseClaim {
            ChatBottomTrace.log(
                "GEOMETRY_CORRECTION_DEFERRED reason=automaticReasoningCollapseOwner"
                    + " distance=\(String(format: "%.2f", snapshot.signedDistanceFromBottom)) "
                    + chatBottomTracePosition
            )
            return
        }

        let positionWasUserOwned = positionIsUserOwned
        let contentHeightDelta = snapshot.contentHeight
            - previousSnapshot.contentHeight
        let geometryDisposition =
            onAutomaticReasoningCollapseGeometry(
                AutomaticReasoningCollapseGeometryChange(
                    anchorID: snapshot.anchorID,
                    previousContentHeight:
                        previousSnapshot.contentHeight,
                    contentHeight: snapshot.contentHeight,
                    previousContainerHeight:
                        previousSnapshot.viewportHeight,
                    containerHeight: snapshot.viewportHeight,
                    signedDistanceFromBottom:
                        snapshot.signedDistanceFromBottom,
                    previousWasAtBottom:
                        previousSnapshot.isAtBottom,
                    positionWasUserOwned: positionWasUserOwned
                )
            ) { ownerID in
                // Root calls this closure only after every admission
                // guard and target calculation succeeds. Establish the
                // local claim and release persistent `.bottom` before
                // root installs the owner and writes UIKit once.
                locallyClaimedAutomaticReasoningCollapseOwnerID = ownerID
                releaseSemanticPosition(userOwned: true)
                ChatBottomTrace.log(
                    "REASONING_COLLAPSE_LOCAL_CLAIM"
                        + " generation=\(ownerID.generation)"
                        + " oldContentH=\(String(format: "%.1f", previousSnapshot.contentHeight))"
                        + " contentH=\(String(format: "%.1f", snapshot.contentHeight))"
                        + " delta=\(String(format: "%.1f", contentHeightDelta)) "
                        + chatBottomTracePosition
                )
            }
        switch geometryDisposition {
        case let .owned(ownerID):
            locallyClaimedAutomaticReasoningCollapseOwnerID = ownerID
            cancelKeyboardViewportMotion()
            ChatBottomTrace.log(
                "GEOMETRY_CORRECTION_CLAIMED reason=automaticReasoningCollapse"
                    + " generation=\(ownerID.generation)"
                    + " distance=\(String(format: "%.2f", snapshot.signedDistanceFromBottom)) "
                    + chatBottomTracePosition
            )
            return
        case .pendingCollapseSample:
            locallyClaimedAutomaticReasoningCollapseOwnerID = nil
            ChatBottomTrace.log(
                "GEOMETRY_CORRECTION_DEFERRED reason=reasoningCollapsePendingSample "
                    + chatBottomTracePosition
            )
            return
        case .consumedUnowned:
            locallyClaimedAutomaticReasoningCollapseOwnerID = nil
            // A recognized collapse decision must not submit a second
            // semantic-bottom command in the same geometry pass.
            ChatBottomTrace.log(
                "GEOMETRY_CORRECTION_DEFERRED reason=reasoningCollapseAuthorizationConsumed "
                    + chatBottomTracePosition
            )
            return
        case .unowned:
            locallyClaimedAutomaticReasoningCollapseOwnerID = nil
        }

        guard !positionWasUserOwned || Date() < keyboardViewportAnimationDeadline else {
            ChatBottomTrace.log(
                "GEOMETRY_CORRECTION_DEFERRED reason=userOwnedPosition "
                    + chatBottomTracePosition
            )
            return
        }
        let isKeyboardViewportChange = previousSnapshot.anchorID == snapshot.anchorID
            && previousSnapshot.viewportHeight > 100
            && abs(snapshot.viewportHeight - previousSnapshot.viewportHeight) > 80
        if isKeyboardViewportChange {
            if bottomDistanceMeasurement.synchronousViewportScrollView === nativeDriver.scrollView,
               bottomDistanceMeasurement.synchronousViewportPublication == bottomDistanceMeasurement.nativePublicationID,
               bottomDistanceMeasurement.synchronousViewportHeight == snapshot.viewportHeight {
                // A self-sizing pass can be coalesced with this resize while
                // the synchronous callback is reentry-guarded. Keep its new
                // target without restoring the old start or duration again.
                if Date() < keyboardViewportAnimationDeadline, !snapshot.isAtBottom {
                    animateBottomForKeyboardViewportChange(
                        bottomOffsetY: snapshot.bottomOffsetY, isRetargeting: true
                    )
                }
                return // Business callbacks above ran; UIKit already owns this resize.
            }
            animateBottomForKeyboardViewportChange(
                bottomOffsetY: snapshot.bottomOffsetY,
                previousOffsetY: previousSnapshot.bottomOffsetY
                    - previousSnapshot.signedDistanceFromBottom
            )
            return
        }
        guard !snapshot.isAtBottom else { return }
        if Date() < keyboardViewportAnimationDeadline {
            // Content size and keyboard insets can commit separately.
            // The active keyboard motion owns both geometry changes;
            // retarget it instead of leaving a native clamp visible
            // until the completion's semantic-bottom handoff.
            animateBottomForKeyboardViewportChange(
                bottomOffsetY: snapshot.bottomOffsetY,
                isRetargeting: true
            )
            return
        }
        // The current tail's admitted native animation owns this in-flight
        // distance. Touch, commands and viewport changes revoke that same owner.
        if nativeDriver.ownsStreamingViewportMotion { return }
        // Hosted text can settle over several layout passes.
        // React to the measured geometry instead of guessing a delay.
        pinToBottom(source: "geometryCorrection")
    }

    private func addScrollPhaseObserver<ObservedContent: View>(
        to content: ObservedContent
    ) -> some View {
        content.onReceive(nativeDriver.userDragWillBeginEvents) { scrollView in
            guard scrollView === nativeDriver.scrollView,
                  scrollView === scrollViewBox.scrollView else { return }
            keyboardMotionSource.clearDeferredOpening(in: scrollView)
            cancelKeyboardViewportMotion()
        }
        .onReceive(nativeDriver.phaseEvents) { event in
            guard let geometry = event.geometry,
                  let publication = geometry.publicationID.base as? NativeChatPublicationID,
                  publication.anchorID == bottomAnchorID else { return }
            handleScrollPhaseChange(
                from: event.oldPhase, to: event.newPhase,
                contentHeight: geometry.contentSize.height,
                contentInsetBottom: geometry.contentInsets.bottom,
                visibleMaxY: geometry.visibleRect.maxY,
                containerHeight: geometry.containerSize.height
            )
        }
    }

    private func handleScrollPhaseChange(
        from oldPhase: NativeChatScrollPhase, to newPhase: NativeChatScrollPhase,
        contentHeight: CGFloat, contentInsetBottom: CGFloat,
        visibleMaxY: CGFloat, containerHeight: CGFloat
    ) {
        let bottomBoundaryY = contentHeight + contentInsetBottom
        let signedDistanceFromBottom = bottomBoundaryY - visibleMaxY
        let isAtBottom = abs(signedDistanceFromBottom) <= 2
        let isNearBottom = signedDistanceFromBottom <= 56
        ChatBottomTrace.log(
            "PHASE old=\(String(describing: oldPhase)) new=\(String(describing: newPhase))"
                + " distance=\(String(format: "%.2f", signedDistanceFromBottom))"
                + " boundaryY=\(String(format: "%.1f", bottomBoundaryY))"
                + " visibleMaxY=\(String(format: "%.1f", visibleMaxY))"
                + " containerH=\(String(format: "%.1f", containerHeight))"
                + " exact=\(isAtBottom) near=\(isNearBottom) "
                + chatBottomTracePosition
        )
        if newPhase == .tracking || newPhase == .interacting {
            if let sequence = edgeNavigationSequence,
               onEdgeNavigationUserTouch(bottomAnchorID, sequence) {
                // Tracking starts before the SwiftUI drag threshold:
                // simply holding the transcript already cancels the jump.
                releaseInterruptedEdgeNavigationPosition()
            }
            beginStreamingFollowTouchPauseIfNeeded()
        }
        switch newPhase {
        case .tracking, .interacting, .decelerating:
            // A new user-owned motion after the recovery command must
            // win over the delayed safety correction.
            locallyClaimedAutomaticReasoningCollapseOwnerID = nil
            if newPhase != .tracking {
                cancelKeyboardViewportMotion()
            }
            onScrollPhaseActivityChanged(
                bottomAnchorID,
                true,
                isAtBottom,
                isNearBottom
            )
            onScrollMotionChanged(bottomAnchorID, newPhase, isAtBottom, isNearBottom)
        case .idle:
            onScrollMotionChanged(bottomAnchorID, .idle, isAtBottom, isNearBottom)
            ownsStreamingFollowTouchPause = false
            onScrollPhaseActivityChanged(
                bottomAnchorID,
                false,
                isAtBottom,
                isNearBottom
            )
            if isSystemScrollToTopAnimation {
                isSystemScrollToTopAnimation = false
                ChatBottomTrace.log(
                    "SYSTEM_TOP_END distance=\(String(format: "%.2f", signedDistanceFromBottom)) "
                        + chatBottomTracePosition
                )
            }
        case .animating:
            // A status-bar tap is reported as a system animation rather
            // than tracking/interacting. Only infer that gesture while
            // no collapse claim exists: the owner's own UIKit offset
            // write can also report idle -> animating. Vertical drags
            // remain explicit preemptors through the phases above.
            let startsFromPinnedBottom = isAtBottom
                || abs(bottomDistanceMeasurement.signedDistanceFromBottom) <= 2
                || positionIsBottomPinned
            let beginsSystemScrollToTop = oldPhase == .idle
                && !isMovingToBottom
                && shouldPinToBottom
                && contentReadyAnchorID == bottomAnchorID
                && !hasAutomaticReasoningCollapseClaim
                && startsFromPinnedBottom
                && Date() >= keyboardViewportAnimationDeadline
            if beginsSystemScrollToTop {
                locallyClaimedAutomaticReasoningCollapseOwnerID = nil
                isSystemScrollToTopAnimation = true
                // Release the native driver's stored target and bottom follow
                // without moving the current scroll position.
                releaseSemanticPosition(userOwned: true)
                ChatBottomTrace.log(
                    "SYSTEM_TOP_RELEASE distance=\(String(format: "%.2f", signedDistanceFromBottom)) "
                        + chatBottomTracePosition
                )
                onSystemScrollToTopStarted(bottomAnchorID)
            }
            onScrollPhaseActivityChanged(
                bottomAnchorID,
                true,
                isAtBottom,
                isNearBottom
            )
        }
    }

    private func releaseInterruptedEdgeNavigationPosition() {
        cancelKeyboardViewportMotion()
        locallyClaimedAutomaticReasoningCollapseOwnerID = nil
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            releaseSemanticPosition(userOwned: true)
        }
        ChatBottomTrace.log("EDGE_INTERRUPTION_NATIVE_RELEASE " + chatBottomTracePosition)
    }

    private func beginStreamingFollowTouchPauseIfNeeded() {
        guard shouldPauseStreamingFollowOnUserTouch,
              !ownsStreamingFollowTouchPause else { return }
        ownsStreamingFollowTouchPause = true
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            // Clear the retained `.bottom` edge without changing the visible
            // offset. Otherwise touch-up can reactivate that old edge and pull
            // the transcript across content that arrived during the hold.
            releaseSemanticPosition(userOwned: true)
        }
        ChatBottomTrace.log(
            "SCROLL_POSITION_RELEASE source=streamTouchPause "
                + chatBottomTracePosition
        )
    }

    private func releaseBottomPosition(for requestID: UUID) {
        guard releasedMessageTargetRequestID != requestID else {
            scheduleMessageTargetReleaseAcknowledgement(for: requestID)
            return
        }
        cancelKeyboardViewportMotion()
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            releaseSemanticPosition(userOwned: false)
        }
        releasedMessageTargetRequestID = requestID
        ChatBottomTrace.log(
            "SCROLL_POSITION_RELEASE source=messageTarget"
                + " request=\(ChatBottomTrace.shortID(requestID)) "
                + chatBottomTracePosition
        )
        scheduleMessageTargetReleaseAcknowledgement(for: requestID)
    }

    private func releaseBottomPosition(
        for releaseID: EdgeNavigationNativeReleaseID
    ) {
        guard releaseID.sourceAnchorID == bottomAnchorID else { return }
        guard releasedEdgeNavigationID != releaseID else {
            scheduleEdgeNavigationReleaseAcknowledgement(for: releaseID)
            return
        }
        cancelKeyboardViewportMotion()
        locallyClaimedAutomaticReasoningCollapseOwnerID = nil
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            // Preserve the currently visible offset while clearing any stored
            // edge/point semantics before the proxy mutates a message window.
            releaseSemanticPosition(userOwned: true)
        }
        releasedEdgeNavigationID = releaseID
        ChatBottomTrace.log(
            "SCROLL_POSITION_RELEASE source=edgeNavigation"
                + " sequence=\(releaseID.sequence) "
                + chatBottomTracePosition
        )
        scheduleEdgeNavigationReleaseAcknowledgement(for: releaseID)
    }

    private func releaseBottomPosition(
        for releaseID: SendPositionNativeReleaseID
    ) {
        guard releaseID.sourceAnchorID == bottomAnchorID else { return }
        guard releasedSendPositionID != releaseID else {
            scheduleSendPositionReleaseAcknowledgement(for: releaseID)
            return
        }
        // Keep the current keyboard owner through the publication handoff.
        // Composer sizing can still shrink the transcript before the release
        // acknowledgement; ending motion here lets that layout clamp become
        // a visible jump before the send's animator has received ownership.
        locallyClaimedAutomaticReasoningCollapseOwnerID = nil
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            releaseSemanticPosition(userOwned: true)
        }
        releasedSendPositionID = releaseID
        ChatBottomTrace.log(
            "SCROLL_POSITION_RELEASE source=sendPosition"
                + " request=\(ChatBottomTrace.shortID(releaseID.requestID)) "
                + chatBottomTracePosition
        )
        scheduleSendPositionReleaseAcknowledgement(for: releaseID)
    }

    private func scheduleMessageTargetReleaseAcknowledgement(
        for requestID: UUID
    ) {
        messageTargetReleaseAckTask?.cancel()
        let releasedAnchorID = bottomAnchorID
        messageTargetReleaseAckTask = Task { @MainActor in
            await awaitNextMainQueueTurn()
            await awaitNextMainQueueTurn()
            guard !Task.isCancelled,
                  releasedMessageTargetRequestID == requestID,
                  messageTargetReleaseID == requestID,
                  bottomAnchorID == releasedAnchorID else {
                return
            }
            onMessageTargetPositionReleased(releasedAnchorID, requestID)
            if releasedMessageTargetRequestID == requestID {
                messageTargetReleaseAckTask = nil
            }
        }
    }

    private func scheduleEdgeNavigationReleaseAcknowledgement(
        for releaseID: EdgeNavigationNativeReleaseID
    ) {
        edgeNavigationReleaseAckTask?.cancel()
        let releasedAnchorID = bottomAnchorID
        edgeNavigationReleaseAckTask = Task { @MainActor in
            await awaitNextMainQueueTurn()
            await awaitNextMainQueueTurn()
            guard !Task.isCancelled,
                  releasedEdgeNavigationID == releaseID,
                  edgeNavigationReleaseID == releaseID,
                  bottomAnchorID == releasedAnchorID,
                  releasedAnchorID == releaseID.sourceAnchorID else {
                return
            }
            onEdgeNavigationPositionReleased(releasedAnchorID, releaseID)
            if releasedEdgeNavigationID == releaseID {
                edgeNavigationReleaseAckTask = nil
            }
        }
    }

    private func scheduleSendPositionReleaseAcknowledgement(
        for releaseID: SendPositionNativeReleaseID
    ) {
        sendPositionReleaseAckTask?.cancel()
        let releasedAnchorID = bottomAnchorID
        sendPositionReleaseAckTask = Task { @MainActor in
            await awaitNextMainQueueTurn()
            await awaitNextMainQueueTurn()
            guard !Task.isCancelled,
                  releasedSendPositionID == releaseID,
                  sendPositionReleaseID == releaseID,
                  bottomAnchorID == releasedAnchorID,
                  releasedAnchorID == releaseID.sourceAnchorID else {
                return
            }
            acknowledgeSendPositionAfterMotion(for: releaseID)
        }
    }

    private func acknowledgeSendPositionAfterMotion(for releaseID: SendPositionNativeReleaseID) {
        guard releasedSendPositionID == releaseID,
              sendPositionReleaseID == releaseID,
              bottomAnchorID == releaseID.sourceAnchorID else { return }
        if bottomDistanceMeasurement.preservedSendRequestID == releaseID.requestID,
           let animator = bottomDistanceMeasurement.keyboardMotionAnimator,
           animator.state == .active {
            guard sendPositionAnimationAckID != releaseID else { return }
            sendPositionAnimationAckID = releaseID
            ChatBottomTrace.log("SEND_POSITION_WAIT phase=ownedAnimationCompletion " + chatBottomTracePosition)
            animator.addCompletion { position in
                guard position == .end,
                      sendPositionAnimationAckID == releaseID,
                      bottomDistanceMeasurement.preservedSendRequestID == releaseID.requestID,
                      releasedSendPositionID == releaseID,
                      let publication = nativeDriver.latestGeometry?.publicationID.base
                        as? NativeChatPublicationID,
                      publication.anchorID == releaseID.sourceAnchorID else { return }
                completeSendPositionRelease(for: releaseID, motionFinished: true)
            }
            return
        }
        completeSendPositionRelease(for: releaseID)
    }

    private func completeSendPositionRelease(
        for releaseID: SendPositionNativeReleaseID, motionFinished: Bool = false
    ) {
        // The animated owner reaches its destination before semantic ownership
        // changes. Never freeze a displayed frame to start a second trajectory.
        sendPositionAnimationAckID = nil
        cancelKeyboardViewportMotion(preservingPresentation: !motionFinished)
        onSendPositionReleased(releaseID.sourceAnchorID, releaseID)
        if releasedSendPositionID == releaseID { sendPositionReleaseAckTask = nil }
    }

    private func awaitNextMainQueueTurn() async {
        await withCheckedContinuation {
            (continuation: CheckedContinuation<Void, Never>) in
            DispatchQueue.main.async {
                continuation.resume()
            }
        }
    }

    private func canReuseInitialBottomOffset() -> Bool {
        // Readiness may be delivered before onAppear. Capture the same first
        // anchor there as well, without deferring or scheduling another write.
        if initialBottomAnchorID == nil {
            initialBottomAnchorID = bottomAnchorID
        }
        guard isOrdinaryConversationReturn,
              initialBottomAnchorID == bottomAnchorID,
              (positionIsBottomPinned || positionHasNoStoredTarget),
              abs(bottomDistanceMeasurement.signedDistanceFromBottom) <= 2
        else { return false }
        // Native bootstrap has already placed this revision exactly at bottom.
        // Avoid replacing that natural layout with a second edge declaration.
        // All baseline geometry correction and tail recovery remain eligible.
        ChatBottomTrace.log("INITIAL_BOTTOM_REUSE " + chatBottomTracePosition)
        return true
    }

    private func pinToBottom(source: String) {
        // Resuming follow can also publish a pin or a layout change. Let the
        // active move to the same edge finish without snapping it to the end.
        if isMovingToBottom { return }
        ChatBottomTrace.log(
            "SCROLL_COMMAND source=native.\(source)"
                + " target=edge.bottom animation=disabled before "
                + chatBottomTracePosition
        )
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            pinSemanticBottom()
        }
        ChatBottomTrace.log(
            "SCROLL_COMMAND source=native.\(source)"
                + " target=edge.bottom animation=disabled after "
                + chatBottomTracePosition
        )
    }

    private func resumeKeyboardViewportMotionIfNeeded() -> Bool {
        guard keyboardBottomFollowIntent else { return false }
        // Both the follow-state and request callbacks can observe this handoff.
        // A motion already started by either callback remains the sole writer.
        guard Date() >= keyboardViewportAnimationDeadline else { return true }
        guard let scrollView = scrollViewBox.scrollView else { return false }
        guard !scrollView.isTracking,
              !scrollView.isDragging,
              !scrollView.isDecelerating else { return true }
        let bottomOffsetY = max(
            -scrollView.adjustedContentInset.top,
            scrollView.contentSize.height - scrollView.bounds.height
                + scrollView.adjustedContentInset.bottom
        )
        let visibleOffsetY = scrollView.layer.presentation()?.bounds.origin.y
            ?? scrollView.contentOffset.y
        guard abs(bottomOffsetY - visibleOffsetY) > 0.5
                || abs(bottomOffsetY - scrollView.contentOffset.y) > 0.5 else {
            return false
        }
        // A queued opening may be admitted after its viewport already shrank.
        // Resume the existing keyboard animation instead of consuming that
        // distance in a disabled semantic-bottom reset.
        ChatBottomTrace.log("KEYBOARD_VIEWPORT_RESUME " + chatBottomTracePosition)
        animateBottomForKeyboardViewportChange(bottomOffsetY: bottomOffsetY)
        return true
    }

    @discardableResult
    private func animateBottomForKeyboardViewportChange(
        bottomOffsetY: CGFloat,
        previousOffsetY: CGFloat? = nil,
        isRetargeting: Bool = false,
        synchronousLayout: Bool = false,
        synchronousPublicationID: AnyHashable? = nil,
        isContentOnlyRetarget: Bool = false,
        preservingSendRequestID: UUID? = nil,
        preservingReadingPosition: Bool = false
    ) -> Bool {
        guard let scrollView = scrollViewBox.scrollView,
              scrollView === nativeDriver.scrollView,
              let publication = (synchronousPublicationID ?? nativeDriver.latestGeometry?.publicationID)?.base
                as? NativeChatPublicationID,
              publication.anchorID == bottomAnchorID,
              !scrollView.isDragging,
              !scrollView.isDecelerating else { return false }
        // Bottom-follow admission owns this motion. Tracking alone can be the
        // dismissal tap; an actual drag or deceleration still preempts it.
        let wasAnimating = Date() < keyboardViewportAnimationDeadline
            && bottomDistanceMeasurement.keyboardMotionScrollView === scrollView
        let wasAnimatingSend = wasAnimating
            && bottomDistanceMeasurement.preservedSendRequestID != nil
        let continuesOwnedSend = wasAnimating
            && preservingSendRequestID != nil
            && preservingSendRequestID == bottomDistanceMeasurement.preservedSendRequestID
        // Once UIKit owns the motion, use its current geometry for both ends.
        // SwiftUI can publish an intermediate offset/inset pair during a
        // reversal; recombining that pair would move past the actual bottom.
        let readingEdit = preservingReadingPosition && isRetargeting
        let targetOffsetY = isRetargeting && wasAnimating && preservingSendRequestID == nil && !readingEdit
            ? max(-scrollView.adjustedContentInset.top,
                  scrollView.contentSize.height - scrollView.bounds.height
                    + scrollView.adjustedContentInset.bottom)
            : bottomOffsetY
        // A deferred geometry publication can arrive after UIKit has already
        // installed the matching keyboard motion. Adopt it with its edge
        // compensation just as we do during synchronous layout. An edit
        // that shrinks the footer can already have clamped the model to its
        // new end. The old keyboard animation still targets the previous end.
        if !wasAnimating, !readingEdit,
           let duration = keyboardMotionSource.inheritedViewportDuration(
               in: scrollView, conversationID: conversationID, targetY: targetOffsetY,
               requiresKeyboardTimingMatch: preservingSendRequestID != nil
           ) {
            bottomDistanceMeasurement.keyboardMotionScrollView = scrollView
            bottomDistanceMeasurement.preservedSendRequestID = preservingSendRequestID
            bottomDistanceMeasurement.keyboardMotionTargetY = targetOffsetY
            nativeDriver.externalViewportMotion = true
            releaseSemanticPosition(userOwned: true)
            keyboardViewportAnimationDeadline = Date().addingTimeInterval(duration + 0.06)
            scheduleKeyboardViewportCompletion(after: duration, preservingReadingPosition: preservingReadingPosition)
            ChatBottomTrace.log("KEYBOARD_VIEWPORT_ADOPT duration=\(duration) " + chatBottomTracePosition)
            return true
        }
        let viewportDuration = keyboardMotionSource.viewportAnimationDuration(synchronousLayout: synchronousLayout)
        // Apply a content-only correction immediately only after both the
        // editor and the owned viewport have landed. The editor's old position
        // is also stationary before its animation is installed; it can also
        // finish before a delayed viewport motion.
        let isLateSettledCorrection = preservingSendRequestID == nil
            && isContentOnlyRetarget && isRetargeting && wasAnimating
            && bottomDistanceMeasurement.keyboardMotionTargetY.map { previousTargetY in
                guard abs(previousTargetY - targetOffsetY) > 0.5,
                      let shownY = scrollView.layer.presentation()?.bounds.origin.y else {
                    return false
                }
                return abs(shownY - previousTargetY) <= 0.5
            } == true
            && keyboardMotionSource.inputPositionIsSettled(
                in: scrollView, conversationID: conversationID
            )
        // Keyboard timing can still be zero when a new send first needs a
        // viewport clamp. An admitted send owns its placement duration from
        // this first layout, even before it has an animator to continue.
        // Immediate keyboard changes without a send keep their own timing.
        if viewportDuration == 0 || isLateSettledCorrection, preservingSendRequestID == nil {
            keyboardViewportCompletionTask?.cancel()
            keyboardViewportCompletionTask = nil
            keyboardViewportAnimationDeadline = .distantPast
            bottomDistanceMeasurement.keyboardMotionScrollView = scrollView
            bottomDistanceMeasurement.preservedSendRequestID = nil
            nativeDriver.externalViewportMotion = true
            releaseSemanticPosition(userOwned: true)
            removeContentOffsetAnimations(from: scrollView)
            UIView.performWithoutAnimation {
                scrollView.setContentOffset(
                    CGPoint(x: scrollView.contentOffset.x, y: targetOffsetY), animated: false
                )
            }
            // Rearm the existing semantic owner while external motion is still
            // set, so this does not submit a second scroll command in layout.
            // A send keeps its own later concrete-row placement authority.
            if !preservingReadingPosition { pinSemanticBottom() }
            bottomDistanceMeasurement.keyboardMotionScrollView = nil
            bottomDistanceMeasurement.keyboardMotionComposerClearance = nil
            nativeDriver.externalViewportMotion = false
            ChatBottomTrace.log(
                "SCROLL_COMMAND source=native.keyboardViewportImmediate"
                    + " settledCorrection=\(isLateSettledCorrection)"
                    + " synchronousLayout=\(synchronousLayout)"
                    + " inheritedDuration=\(UIView.inheritedAnimationDuration)"
                    + " targetY=\(String(format: "%.2f", targetOffsetY)) "
                    + chatBottomTracePosition
            )
            return true
        }
        let presentedOffsetY = scrollView.layer.presentation()?.bounds.origin.y
        // A semantic edge or content-size clamp can already have changed the
        // model offset. Start from the visible position, not that interim
        // model value; the previous geometry is the settled initial position.
        let startOffsetY = wasAnimating && !readingEdit
            ? (presentedOffsetY ?? scrollView.contentOffset.y)
            : (previousOffsetY ?? presentedOffsetY ?? scrollView.contentOffset.y)
        guard abs(startOffsetY - targetOffsetY) > 0.5
                || abs(scrollView.contentOffset.y - targetOffsetY) > 0.5 else {
            // Estimated send rows can initially keep the old offset legal.
            // Their measured height and the shrinking composer arrive later
            // in this same keyboard transition. Keep that transition's owner
            // so a later legal-range clamp is retargeted before it is shown.
            if let preservingSendRequestID, !wasAnimating {
                bottomDistanceMeasurement.keyboardMotionScrollView = scrollView
                bottomDistanceMeasurement.preservedSendRequestID = preservingSendRequestID
                bottomDistanceMeasurement.keyboardMotionTargetY = targetOffsetY
                // This reserves a possible retarget, but nothing is moving
                // yet. Do not hold the send's concrete landing behind it.
                releaseSemanticPosition(userOwned: true)
                // A zero-duration keyboard event must not expire this new
                // send's reservation before its measured clamp can arrive.
                let holdDuration = viewportDuration > 0 ? viewportDuration : chatSendPlacementDuration
                keyboardViewportAnimationDeadline = Date().addingTimeInterval(holdDuration + 0.06)
                scheduleKeyboardViewportCompletion(after: holdDuration)
                ChatBottomTrace.log("KEYBOARD_VIEWPORT_HOLD_SEND " + chatBottomTracePosition)
            }
            return true
        }
        let previousTargetY = bottomDistanceMeasurement.keyboardMotionTargetY
        let remainingDuration = max(0.01, keyboardViewportAnimationDeadline.timeIntervalSinceNow - 0.06)
        let extendsLateSend = continuesOwnedSend
            && remainingDuration < 0.10
            && targetOffsetY < (previousTargetY ?? startOffsetY) - 0.5
        let duration: TimeInterval
        if extendsLateSend {
            // Do not compress a late measured-height correction into the last
            // one or two frames. Only this exceptional tail gets more time;
            // the normal send retains its original ease-out and completion.
            duration = min(chatSendPlacementDuration, max(0.10, abs(targetOffsetY - startOffsetY) / 250))
            keyboardViewportAnimationDeadline = Date().addingTimeInterval(duration + 0.06)
        } else if readingEdit {
            // The remaining keyboard time can be shorter than one frame. An
            // admitted edit keeps its normal lift duration and its reading position.
            duration = max(NativeChatTranscriptController.composerEditDuration, wasAnimating ? remainingDuration : 0)
            keyboardViewportAnimationDeadline = Date().addingTimeInterval(duration + 0.06)
        } else if isRetargeting, wasAnimating {
            duration = remainingDuration
        } else {
            duration = max(0.01, preservingSendRequestID != nil
                ? chatSendPlacementDuration : viewportDuration)
            keyboardViewportAnimationDeadline = Date().addingTimeInterval(duration + 0.06)
        }
        // Release semantic edge layout while UIKit owns this transition.
        bottomDistanceMeasurement.keyboardMotionScrollView = scrollView
        bottomDistanceMeasurement.preservedSendRequestID = preservingSendRequestID
        nativeDriver.externalViewportMotion = true
        releaseSemanticPosition(userOwned: true)
        let start = CGPoint(x: scrollView.contentOffset.x, y: startOffsetY)
        let target = CGPoint(x: start.x, y: targetOffsetY)
        let options = UIView.AnimationOptions(
            rawValue: UInt(max(0, keyboardMotionSource.animationCurve)) << 16
        ).union([.beginFromCurrentState, .allowUserInteraction, .overrideInheritedDuration])
        ChatBottomTrace.log(
            "SCROLL_COMMAND source=native.keyboardViewportAnimation"
                + " synchronousLayout=\(synchronousLayout) animationsEnabled=\(UIView.areAnimationsEnabled)"
                + " inheritedDuration=\(UIView.inheritedAnimationDuration)"
                + " preservingSend=\(preservingSendRequestID.map { ChatBottomTrace.shortID($0) } ?? "nil")"
                + " retarget=\(isRetargeting)"
                + " startY=\(String(format: "%.2f", startOffsetY))"
                + " targetY=\(String(format: "%.2f", targetOffsetY))"
                + " nativeOffsetY=\(String(format: "%.2f", scrollView.contentOffset.y))"
                + " nativeBottomY=\(String(format: "%.2f", max(-scrollView.adjustedContentInset.top, scrollView.contentSize.height - scrollView.bounds.height + scrollView.adjustedContentInset.bottom)))"
                + " duration=\(String(format: "%.3f", duration)) "
                + chatBottomTracePosition
        )
        // Keep an active UIKit animation available to beginFromCurrentState.
        // Removing it first loses the motion that an interruption must inherit.
        let hasOffsetAnimation = (scrollView.layer.animationKeys() ?? []).contains { key in
            (scrollView.layer.animation(forKey: key) as? CAPropertyAnimation)?.keyPath == "bounds.origin"
        }
        if wasAnimating, preservingSendRequestID != nil || readingEdit, hasOffsetAnimation,
           let previousTargetY = bottomDistanceMeasurement.keyboardMotionTargetY,
           abs(previousTargetY - targetOffsetY) > 0.5,
           abs(scrollView.contentOffset.y - targetOffsetY) <= 0.5 {
            // Self-sizing or an editor shrink can already clamp the model to the new destination.
            // Animating that same value is a no-op: the old additive animation
            // then rides on the new base and exposes the entire clamp at once.
            // Restore its original model base before beginFromCurrentState
            // retargets the live animation from its presentation position.
            UIView.performWithoutAnimation {
                scrollView.setContentOffset(
                    CGPoint(x: scrollView.contentOffset.x, y: previousTargetY), animated: false
                )
            }
            ChatBottomTrace.log("KEYBOARD_SEND_RESTORE_ANIMATION_BASE " + chatBottomTracePosition)
        }
        // A send can own this transition before it needs any movement. If a
        // later layout already clamped the model, its first real animation
        // still has to start at the position currently visible on screen.
        if !wasAnimating || ((preservingSendRequestID != nil || readingEdit) && !hasOffsetAnimation) {
            removeContentOffsetAnimations(from: scrollView)
            UIView.performWithoutAnimation {
                scrollView.setContentOffset(start, animated: false)
            }
        }
        bottomDistanceMeasurement.keyboardMotionTargetY = targetOffsetY
        let animations = {
            scrollView.setContentOffset(target, animated: false)
        }
        if preservingSendRequestID != nil {
            // Ordinary retargets keep the existing ease-out and UIKit edge
            // compensation. Only an additional downward correction in the
            // final 100 ms needs a bounded continuation from the visible frame.
            if wasAnimatingSend,
               bottomDistanceMeasurement.keyboardAnimatorScrollView === scrollView,
               let animator = bottomDistanceMeasurement.keyboardMotionAnimator,
               animator.state == .active {
                if extendsLateSend {
                    let pendingRelease = sendPositionAnimationAckID
                    sendPositionAnimationAckID = nil
                    removeContentOffsetAnimations(from: scrollView)
                    UIView.performWithoutAnimation {
                        scrollView.setContentOffset(start, animated: false)
                    }
                    // Approximate the outgoing ease-out's tail velocity from
                    // its remaining travel. A monotone cubic carries it into
                    // the corrected destination and ends at rest, without a
                    // spring or an overshoot. Never carry velocity away from
                    // the newly measured destination.
                    let travel = targetOffsetY - startOffsetY
                    let priorTravel = (previousTargetY ?? startOffsetY) - startOffsetY
                    let velocity = priorTravel * travel > 0
                        ? 2 * priorTravel / remainingDuration : 0
                    let initialSlope = abs(travel) > 0.5
                        ? max(0, min(3, velocity * duration / travel)) : 0
                    let timing = UICubicTimingParameters(
                        controlPoint1: CGPoint(x: 1.0 / 3.0, y: initialSlope / 3),
                        controlPoint2: CGPoint(x: 2.0 / 3.0, y: 1)
                    )
                    let continuation = UIViewPropertyAnimator(duration: duration, timingParameters: timing)
                    bottomDistanceMeasurement.keyboardAnimatorScrollView = scrollView
                    bottomDistanceMeasurement.keyboardMotionAnimator = continuation
                    continuation.addAnimations(animations)
                    continuation.startAnimation()
                    // A release already waiting on the replaced animator must
                    // now wait for this same send's actual landing instead.
                    if let pendingRelease { acknowledgeSendPositionAfterMotion(for: pendingRelease) }
                    ChatBottomTrace.log("SEND_VIEWPORT_ANIMATION_CONTINUE_LATE " + chatBottomTracePosition)
                } else {
                    animator.addAnimations(animations)
                    ChatBottomTrace.log("SEND_VIEWPORT_ANIMATION_RETARGET " + chatBottomTracePosition)
                }
            } else {
                finishKeyboardMotionAnimator(in: scrollView)
                // Settle most of the visible travel earlier while retaining the
                // completion window for late composer/row measurements. Merely
                // shortening that window can release a send before its retarget.
                let timing = UICubicTimingParameters(
                    controlPoint1: CGPoint(x: 0.20, y: 0.65),
                    controlPoint2: CGPoint(x: 0.30, y: 1)
                )
                let animator = extendsLateSend
                    ? UIViewPropertyAnimator(duration: duration, curve: .easeOut)
                    : UIViewPropertyAnimator(duration: duration, timingParameters: timing)
                bottomDistanceMeasurement.keyboardAnimatorScrollView = scrollView
                bottomDistanceMeasurement.keyboardMotionAnimator = animator
                animator.addAnimations(animations)
                animator.startAnimation()
                ChatBottomTrace.log("SEND_VIEWPORT_ANIMATION_BEGIN " + chatBottomTracePosition)
            }
        } else {
            finishKeyboardMotionAnimator(in: scrollView)
            let sharesKeyboardSpring = !isRetargeting && keyboardMotionSource.animationCurve == 7
                && keyboardMotionSource.animateViewport(
                    in: scrollView, conversationID: conversationID,
                    duration: duration, animations: animations
                )
            if !sharesKeyboardSpring {
                UIView.animate(withDuration: duration, delay: 0, options: options, animations: animations)
            }
        }
        scheduleKeyboardViewportCompletion(after: duration, preservingReadingPosition: preservingReadingPosition)
        return true
    }

    private func finishKeyboardMotionAnimator(
        in scrollView: UIScrollView,
        at position: UIViewAnimatingPosition = .current
    ) {
        guard bottomDistanceMeasurement.keyboardAnimatorScrollView === scrollView else { return }
        let animator = bottomDistanceMeasurement.keyboardMotionAnimator
        bottomDistanceMeasurement.keyboardMotionAnimator = nil
        bottomDistanceMeasurement.keyboardAnimatorScrollView = nil
        if let animator, animator.state == .active {
            animator.stopAnimation(false)
            animator.finishAnimation(at: position)
        }
    }

    private func removeContentOffsetAnimations(from scrollView: UIScrollView) {
        finishKeyboardMotionAnimator(in: scrollView)
        // UIKit can add multiple additive animations for the same property
        // (bounds.origin, bounds.origin-2, ...). Replacing only the first one
        // leaves another delta applied on top of the new keyboard motion.
        for key in scrollView.layer.animationKeys() ?? [] {
            guard let animation = scrollView.layer.animation(forKey: key) as? CAPropertyAnimation,
                  animation.keyPath == "bounds.origin" else { continue }
            scrollView.layer.removeAnimation(forKey: key)
        }
    }

    private func cancelKeyboardViewportMotion(preservingPresentation: Bool = true) {
        sendPositionAnimationAckID = nil
        bottomDistanceMeasurement.keyboardMotionTargetY = nil
        bottomDistanceMeasurement.keyboardMotionComposerClearance = nil
        bottomDistanceMeasurement.preservedSendRequestID = nil
        bottomDistanceMeasurement.synchronousViewportScrollView = nil
        bottomDistanceMeasurement.synchronousViewportPublication = nil
        bottomDistanceMeasurement.synchronousViewportHeight = nil
        keyboardViewportCompletionTask?.cancel()
        keyboardViewportCompletionTask = nil
        let ownedScrollView = bottomDistanceMeasurement.keyboardMotionScrollView
        bottomDistanceMeasurement.keyboardMotionScrollView = nil
        if preservingPresentation, Date() < keyboardViewportAnimationDeadline,
           let scrollView = ownedScrollView {
            let presentedOffset = scrollView.layer.presentation()?.bounds.origin
                ?? scrollView.contentOffset
            removeContentOffsetAnimations(from: scrollView)
            UIView.performWithoutAnimation {
                scrollView.setContentOffset(presentedOffset, animated: false)
            }
        } else if let ownedScrollView {
            finishKeyboardMotionAnimator(in: ownedScrollView)
        }
        keyboardViewportAnimationDeadline = .distantPast
        if let ownedScrollView, nativeDriver.scrollView === ownedScrollView {
            nativeDriver.externalViewportMotion = false
        }
    }

    private func scheduleKeyboardViewportCompletion(after duration: TimeInterval, preservingReadingPosition: Bool = false) {
        keyboardViewportCompletionTask?.cancel()
        guard let ownedScrollView = bottomDistanceMeasurement.keyboardMotionScrollView else {
            keyboardViewportCompletionTask = nil
            return
        }
        let ownedViewportHeight = ownedScrollView.bounds.height
            - ownedScrollView.adjustedContentInset.top
            - ownedScrollView.adjustedContentInset.bottom
        keyboardViewportCompletionTask = Task { @MainActor [weak ownedScrollView] in
            try? await Task.sleep(for: .seconds(duration + 0.08))
            guard !Task.isCancelled else { return }
            keyboardViewportCompletionTask = nil
            keyboardViewportAnimationDeadline = .distantPast
            guard let ownedScrollView,
                  bottomDistanceMeasurement.keyboardMotionScrollView === ownedScrollView else { return }
            finishKeyboardMotionAnimator(in: ownedScrollView, at: .end)
            bottomDistanceMeasurement.keyboardMotionScrollView = nil
            bottomDistanceMeasurement.keyboardMotionTargetY = nil
            bottomDistanceMeasurement.keyboardMotionComposerClearance = nil
            let wasPreservingSend = bottomDistanceMeasurement.preservedSendRequestID != nil
            bottomDistanceMeasurement.preservedSendRequestID = nil
            guard nativeDriver.scrollView === ownedScrollView else { return }
            nativeDriver.externalViewportMotion = false
            // This owner only preserves the dismissal viewport. The send's
            // concrete-row completion alone may rearm automatic following.
            guard !wasPreservingSend, !preservingReadingPosition else { return }
            guard scrollViewBox.scrollView === ownedScrollView,
                  let publication = nativeDriver.latestGeometry?.publicationID.base
                    as? NativeChatPublicationID,
                  publication.anchorID == bottomAnchorID,
                  shouldPinToBottom,
                  contentReadyAnchorID == bottomAnchorID,
                  !hasAutomaticReasoningCollapseClaim else {
                ChatBottomTrace.log(
                    "KEYBOARD_VIEWPORT_COMPLETION branch=drop-ineligible"
                        + " collapseClaim=\(hasAutomaticReasoningCollapseClaim) "
                        + chatBottomTracePosition
                )
                keyboardViewportCompletionTask = nil
                return
            }
            ChatBottomTrace.log(
                "KEYBOARD_VIEWPORT_COMPLETION"
                    + " distance=\(String(format: "%.2f", bottomDistanceMeasurement.signedDistanceFromBottom)) "
                    + chatBottomTracePosition
            )
            let bottomY = max(-ownedScrollView.adjustedContentInset.top,
                ownedScrollView.contentSize.height - ownedScrollView.bounds.height
                    + ownedScrollView.adjustedContentInset.bottom)
            let shownY = ownedScrollView.layer.presentation()?.bounds.origin.y
                ?? ownedScrollView.contentOffset.y
            let viewportHeight = ownedScrollView.bounds.height
                - ownedScrollView.adjustedContentInset.top
                - ownedScrollView.adjustedContentInset.bottom
            let viewportChanged = abs(viewportHeight - ownedViewportHeight) > 0.5
            if !viewportChanged, abs(shownY - bottomY) <= 0.5 {
                keyboardMotionSource.clearDeferredOpening(in: ownedScrollView)
            }
            if allowsAutomaticBottomFollow,
               viewportChanged || (
                   abs(ownedScrollView.contentOffset.y - bottomY) <= 0.5
                    && abs(shownY - bottomY) <= 0.5
               ) {
                // A changed viewport belongs to the next layout transition.
                // This completion may restore following, but must not move to
                // that newer bottom or block its synchronous keyboard motion.
                nativeDriver.armBottomPin()
            } else {
                resetToBottom(source: "keyboardViewportCompletion")
            }
            keyboardViewportCompletionTask = nil
        }
    }

    private func resetToBottom(source: String) {
        ChatBottomTrace.log(
            "SCROLL_COMMAND source=nativeReset.\(source)"
                + " target=edge.bottom animation=disabled before "
                + chatBottomTracePosition
        )
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            pinSemanticBottom()
        }
        ChatBottomTrace.log(
            "SCROLL_COMMAND source=nativeReset.\(source)"
                + " target=edge.bottom animation=disabled after "
                + chatBottomTracePosition
        )
    }
}

private struct GroupChatHeaderAvatars: View {
    let members: [AssistantProfile]

    private let visibleMemberLimit = 4
    private let avatarSize: CGFloat = 22

    var body: some View {
        HStack(spacing: -8) {
            ForEach(Array(members.prefix(visibleMemberLimit).enumerated()), id: \.element.id) { index, member in
                Group {
                    if index == 0 {
                        SponsorWearableAvatar(target: .assistant, badgeSize: 13) {
                            avatar(member)
                        }
                    } else {
                        avatar(member)
                            .opacity(1 - Double(index) * 0.18)
                    }
                }
                // Keep the clear primary avatar in front of the fading members.
                .zIndex(Double(visibleMemberLimit - index))
            }

            if members.count > visibleMemberLimit {
                Image(systemName: "ellipsis")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: avatarSize, height: avatarSize)
                    .background(Color(uiColor: .secondarySystemGroupedBackground), in: Circle())
                    .overlay {
                        Circle()
                            .strokeBorder(Color(uiColor: .systemBackground), lineWidth: 1.25)
                    }
                    .opacity(0.5)
            }
        }
        .fixedSize()
        .accessibilityHidden(true)
    }

    private func avatar(_ member: AssistantProfile) -> some View {
        // Reuse the small, asynchronously decoded avatar cache here.
        SearchResultAvatar(
            descriptor: .assistant(name: member.name, avatar: member.avatar),
            size: avatarSize
        )
        .background(Color(uiColor: .secondarySystemGroupedBackground), in: Circle())
        .overlay {
            Circle()
                .strokeBorder(Color(uiColor: .systemBackground), lineWidth: 1.25)
        }
    }
}

private struct CalendarPill: View {
    @Environment(AppModel.self) private var model
    var interactionOnly = false
    var displayOnly = false

    private var displayName: String {
        model.selectedConversationIsGroupChat ? L10n.lookup("群聊") : model.currentAssistant.name
    }

    var body: some View {
        let members = model.selectedConversationAssistantProfiles
        let pill = label(members: members)
        if displayOnly {
            pill.accessibilityHidden(true)
        } else {
            Group {
                if #unavailable(iOS 18) {
                    pill.overlay {
                        LegacyAssistantPillButton(onTap: selectAssistant, onHold: showCalendar)
                    }
                } else {
                    pill.gesture(
                        LongPressGesture(minimumDuration: 0.42, maximumDistance: 18)
                            .exclusively(before: TapGesture())
                            .onEnded { value in
                                switch value {
                                case .first(true): showCalendar()
                                case .second: selectAssistant()
                                default: break
                                }
                            }
                    )
                }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(L10n.format("当前助手：%@", [String(describing: displayName)]))
            .accessibilityValue(model.selectedConversationIsGroupChat ? members.map(\.name).joined(separator: "、") : "")
            .accessibilityHint(L10n.lookup("轻点选择助手，长按打开共享日历"))
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { selectAssistant() }
            .accessibilityAction(named: Text(L10n.lookup("打开共享日历"))) { showCalendar() }
        }
    }

    private func selectAssistant() {
        model.performCardHaptic()
        model.isAssistantSelectorPresented = true
    }

    private func showCalendar() {
        model.performCardHaptic()
        model.isCalendarPresented = true
    }

    private func label(members: [AssistantProfile]) -> some View {
        HStack(spacing: 6) {
            if !model.selectedConversationIsGroupChat {
                SponsorWearableAvatar(target: .assistant, badgeSize: 13) {
                    AssistantAvatarView(
                        profile: members.first ?? model.currentAssistant,
                        size: 22
                    )
                }
            }

            if model.selectedConversationIsGroupChat {
                Image(systemName: "person.2")
                    .font(.system(size: 16, weight: .medium))
                    .frame(width: 22, height: 22)
                    .accessibilityHidden(true)

                GroupChatHeaderAvatars(members: members)
            } else {
                Text(displayName)
                    .font(.system(size: 14, weight: .semibold))
                    .lineLimit(1)
            }
        }
        .opacity(interactionOnly ? 0 : 1)
        .padding(.horizontal, 10)
        .frame(height: 44)
        .moccaInteractiveGlass(in: Capsule(), enabled: !interactionOnly)
        // The visible pill is compact, while the transparent iOS 26
        // interaction twin keeps the original comfortable 50pt height.
        .frame(height: 50)
        .contentShape(Capsule())
    }
}

// On iOS 17, deliver a short press through UIControl. A recognized hold
// cancels touch-up so the assistant picker and calendar open independently.
private struct LegacyAssistantPillButton: UIViewRepresentable {
    let onTap: () -> Void
    let onHold: () -> Void

    func makeUIView(context: Context) -> PressButton {
        PressButton(frame: .zero)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: PressButton, context: Context) -> CGSize? {
        proposal.replacingUnspecifiedDimensions()
    }

    func updateUIView(_ button: PressButton, context: Context) {
        button.onTap = onTap
        button.onHold = onHold
    }

    final class PressButton: UIButton {
        var onTap: (() -> Void)?
        var onHold: (() -> Void)?

        override init(frame: CGRect) {
            super.init(frame: frame)
            isAccessibilityElement = false
            addTarget(self, action: #selector(tapped), for: .touchUpInside)
            let hold = UILongPressGestureRecognizer(target: self, action: #selector(held(_:)))
            hold.minimumPressDuration = 0.42
            hold.allowableMovement = 18
            hold.cancelsTouchesInView = true
            addGestureRecognizer(hold)
        }

        required init?(coder: NSCoder) { nil }

        override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
            UIBezierPath(roundedRect: bounds, cornerRadius: bounds.height / 2).contains(point)
        }

        @objc private func tapped() { onTap?() }

        @objc private func held(_ sender: UILongPressGestureRecognizer) {
            if sender.state == .began { onHold?() }
        }
    }
}

private struct EmptyConversationView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(AppModel.self) private var model
    @State private var armedSponsorTier: SponsorTier?
    @State private var wornAssistantItem: SponsorWardrobeItem?
    @State private var sponsorDropEvents: [SponsorEasterEggDropEvent] = []
    @State private var sponsorEggTapCount = 0
    @State private var sponsorEggShakePhase: CGFloat = 0

    private var setupAccent: Color {
        Color(uiColor: model.themeActionUIColor)
    }

    var body: some View {
        Group {
            if model.hasReadyChatModel {
                VStack(spacing: 16) {
                    ZStack(alignment: .topTrailing) {
                        AssistantAvatarView(
                            profile: model.selectedConversationDisplayAssistant,
                            size: 68
                        )

                        if let armedSponsorTier {
                            Button {
                                tapSponsorEasterEgg()
                            } label: {
                                SponsorAvatarBadgeIcon(
                                    item: SponsorWardrobeItem(tier: armedSponsorTier),
                                    size: 28
                                )
                                .padding(6)
                                .contentShape(Circle())
                            }
                            .buttonStyle(.plain)
                            .offset(x: 4, y: -4)
                            .modifier(
                                SponsorEasterEggShakeEffect(
                                    amount: reduceMotion ? 0 : 4.5,
                                    phase: sponsorEggShakePhase
                                )
                            )
                            .accessibilityLabel(
                                L10n.format("%@彩蛋", [String(describing: armedSponsorTier.chatBadgeName)])
                            )
                            .accessibilityHint(L10n.lookup("前两次会摇晃，第三次会掉下来"))
                        }

                        if armedSponsorTier == nil, let wornAssistantItem {
                            Button {
                                dropWornSponsorEasterEgg(wornAssistantItem)
                            } label: {
                                SponsorAvatarBadgeIcon(
                                    item: wornAssistantItem,
                                    size: 28
                                )
                                .padding(6)
                                .contentShape(Circle())
                            }
                            .buttonStyle(.plain)
                            .offset(x: 4, y: -4)
                            .accessibilityLabel(L10n.format("点一下%@彩蛋", [L10n.lookup(wornAssistantItem.name)]))
                            .accessibilityHint(L10n.lookup("会掉下同款小彩蛋"))
                        }

                        ForEach(sponsorDropEvents) { event in
                            SponsorEasterEggDropView(event: event)
                                .id(event.id)
                        }
                    }

                    Text(model.selectedConversationIsGroupChat
                        ? L10n.lookup("和大家聊点什么")
                        : L10n.assistantPrompt("和%@聊点什么", name: model.currentAssistant.name))
                        .font(.system(size: 22, weight: .semibold))

                    if model.selectedConversationIsGroupChat {
                        Text(model.selectedConversationAssistantNames)
                            .font(.system(size: 14))
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 28)
                    }
                }
            } else {
                VStack(spacing: 18) {
                    Image(systemName: "link.badge.plus")
                        .font(.system(size: 32, weight: .semibold))
                        .foregroundStyle(setupAccent)
                        .frame(width: 72, height: 72)
                        .background(setupAccent.opacity(0.11), in: Circle())
                        .overlay {
                            Circle()
                                .stroke(setupAccent.opacity(0.18), lineWidth: 0.8)
                        }

                    VStack(spacing: 7) {
                        Text(L10n.lookup("还没有连接聊天模型"))
                            .font(.system(size: 22, weight: .semibold))
                        Text(L10n.lookup("添加服务商的 API Key 和模型后，就可以开始聊天。"))
                            .font(.system(size: 14))
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                    }

                    Button {
                        model.performCardHaptic()
                        model.isProviderSettingsPresented = true
                    } label: {
                        HStack(spacing: 8) {
                            Text(L10n.lookup("连接模型"))
                            Image(systemName: "arrow.right")
                                .font(.system(size: 14, weight: .bold))
                        }
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 22)
                        .frame(height: 44)
                        .background(setupAccent, in: Capsule())
                        .overlay {
                            Capsule()
                                .stroke(Color.white.opacity(0.16), lineWidth: 0.8)
                        }
                        .shadow(color: setupAccent.opacity(0.18), radius: 8, y: 4)
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .task(id: model.selectedConversationID) {
            refreshSponsorEasterEgg()
        }
        .onReceive(NotificationCenter.default.publisher(for: .sponsorEasterEggDidChange)) { _ in
            withAnimation(.spring(response: 0.3, dampingFraction: 0.72)) {
                refreshSponsorEasterEgg()
            }
        }
        .frame(maxWidth: .infinity)
    }

    private func refreshSponsorEasterEgg() {
        let nextArmedTier = SponsorEasterEggPersistence.armedTier(
            for: model.selectedConversationID
        )
        if nextArmedTier != armedSponsorTier {
            sponsorEggTapCount = 0
            sponsorEggShakePhase = 0
        }
        armedSponsorTier = nextArmedTier
        wornAssistantItem = SponsorEasterEggPersistence.wornWardrobeItem(
            for: .assistant
        )
    }

    private func tapSponsorEasterEgg() {
        guard armedSponsorTier != nil else { return }
        model.performCardHaptic()

        if sponsorEggTapCount < 2 {
            sponsorEggTapCount += 1
            withAnimation(.linear(duration: 0.38)) {
                sponsorEggShakePhase += 1
            }
        } else {
            sponsorEggTapCount = 0
            dropSponsorEasterEgg()
        }
    }

    private func dropSponsorEasterEgg() {
        guard let tier = SponsorEasterEggPersistence.consumeArmedEgg(
            for: model.selectedConversationID
        ) else { return }

        let event = SponsorEasterEggDropEvent(
            item: SponsorWardrobeItem(tier: tier),
            particleCount: 1
        )
        appendSponsorDropEvent(event)
        refreshSponsorEasterEgg()
    }

    private func dropWornSponsorEasterEgg(_ item: SponsorWardrobeItem) {
        model.performCardHaptic()
        appendSponsorDropEvent(
            SponsorEasterEggDropEvent(item: item, particleCount: 4)
        )
    }

    private func appendSponsorDropEvent(_ event: SponsorEasterEggDropEvent) {
        sponsorDropEvents.append(event)
        if sponsorDropEvents.count > 3 {
            sponsorDropEvents.removeFirst(sponsorDropEvents.count - 3)
        }
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(1.15))
            sponsorDropEvents.removeAll { $0.id == event.id }
        }
    }
}

private struct SponsorEasterEggShakeEffect: GeometryEffect {
    let amount: CGFloat
    var phase: CGFloat

    var animatableData: CGFloat {
        get { phase }
        set { phase = newValue }
    }

    func effectValue(size: CGSize) -> ProjectionTransform {
        let translation = amount * sin(phase * .pi * 6)
        return ProjectionTransform(
            CGAffineTransform(translationX: translation, y: 0)
        )
    }
}

private struct SponsorEasterEggDropEvent: Identifiable {
    let id = UUID()
    let item: SponsorWardrobeItem
    let particleCount: Int
}

private struct SponsorEasterEggDropView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let event: SponsorEasterEggDropEvent
    @State private var dropped = false

    var body: some View {
        ZStack {
            ForEach(0..<max(1, event.particleCount), id: \.self) { index in
                Text(event.item.emoji)
                    .font(.system(size: index.isMultiple(of: 2) ? 21 : 18))
                    .frame(width: 30, height: 30)
                    .offset(
                        x: dropped
                            ? CGFloat((index % 3) - 1) * 18 - 7
                            : 7,
                        y: dropped
                            ? (reduceMotion ? 20 : 78 + CGFloat(index % 2) * 22)
                            : -7
                    )
                    .rotationEffect(
                        .degrees(
                            dropped && !reduceMotion
                                ? Double((index - 1) * 28)
                                : 0
                        )
                    )
                    .scaleEffect(dropped ? 0.62 : 1)
                    .opacity(dropped ? 0 : 1)
                    .animation(
                        .easeIn(duration: reduceMotion ? 0.32 : 0.82)
                            .delay(Double(index) * 0.045),
                        value: dropped
                    )
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
        .onAppear {
            dropped = true
        }
    }
}

private struct MessageBlankLongPressSurface: UIViewRepresentable {
    let onLongPress: (CGPoint) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onLongPress: onLongPress)
    }

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.backgroundColor = .clear

        let recognizer = UILongPressGestureRecognizer(
            target: context.coordinator,
            action: #selector(Coordinator.handleLongPress(_:))
        )
        recognizer.minimumPressDuration = 0.5
        recognizer.allowableMovement = 10
        recognizer.cancelsTouchesInView = false
        recognizer.delaysTouchesBegan = false
        recognizer.delaysTouchesEnded = false
        recognizer.delegate = context.coordinator
        view.addGestureRecognizer(recognizer)

        return view
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        context.coordinator.onLongPress = onLongPress
    }

    @MainActor
    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var onLongPress: (CGPoint) -> Void

        init(onLongPress: @escaping (CGPoint) -> Void) {
            self.onLongPress = onLongPress
        }

        @objc func handleLongPress(_ recognizer: UILongPressGestureRecognizer) {
            guard recognizer.state == .began,
                  DrawerInlineActionTapGate.allowsAction else {
                return
            }
            onLongPress(recognizer.location(in: recognizer.view?.window))
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            MessageBlankLongPressGuard.allowsRecognition(in: gestureRecognizer.view)
        }

        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            MessageBlankLongPressGuard.allowsRecognition(in: gestureRecognizer.view)
        }

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
        ) -> Bool {
            true
        }
    }
}

private struct UserBubbleSendAnimationModifier: ViewModifier {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isPresented: Bool
    @State private var didStart = false

    let style: UserBubbleSendAnimationStyle
    let request: UserBubbleSendAnimationRequest?
    let isEnabled: Bool
    let onStarted: (UUID) -> Void

    init(
        style: UserBubbleSendAnimationStyle,
        request: UserBubbleSendAnimationRequest?,
        isEnabled: Bool,
        onStarted: @escaping (UUID) -> Void
    ) {
        self.style = style
        self.request = request
        self.isEnabled = isEnabled
        self.onStarted = onStarted
        _isPresented = State(
            initialValue: request?.style != style || !isEnabled
        )
    }

    private var matchingRequest: UserBubbleSendAnimationRequest? {
        request?.style == style ? request : nil
    }

    @ViewBuilder
    func body(content: Content) -> some View {
        if matchingRequest != nil || didStart {
            let transform = initialTransform(for: style)
            let showsEntranceStart = !isPresented
                && matchingRequest != nil
                && isEnabled
                && !reduceMotion
            content
                .scaleEffect(
                    showsEntranceStart ? transform.scale : 1,
                    anchor: .bottomTrailing
                )
                .opacity(showsEntranceStart ? transform.opacity : 1)
                .offset(
                    x: showsEntranceStart ? transform.offset.width : 0,
                    y: showsEntranceStart ? transform.offset.height : 0
                )
                .onAppear {
                    startIfNeeded()
                }
                .onChange(of: isEnabled) { _, enabled in
                    guard !enabled else { return }
                    revealWithoutAnimation()
                    if let request = matchingRequest {
                        onStarted(request.id)
                    }
                }
        } else {
            content
        }
    }

    private func startIfNeeded() {
        guard !didStart else { return }
        guard let request = matchingRequest else {
            revealWithoutAnimation()
            return
        }
        didStart = true

        guard isEnabled, !reduceMotion else {
            revealWithoutAnimation()
            onStarted(request.id)
            return
        }

        // Match Float Up and Lively: retain the request until the entrance
        // finishes, so the waiting indicator can follow this existing signal.
        withAnimation(animation(for: style), completionCriteria: .removed) {
            isPresented = true
        } completion: {
            onStarted(request.id)
        }
    }

    private func revealWithoutAnimation() {
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            isPresented = true
        }
    }

    private func initialTransform(
        for style: UserBubbleSendAnimationStyle
    ) -> (scale: CGFloat, opacity: Double, offset: CGSize) {
        switch style {
        case .softPop:
            (0.86, 0.34, CGSize(width: 8, height: 10))
        case .floatUp:
            (1, 0.90, CGSize(width: 0, height: 46))
        case .lively:
            (1, 1, .zero)
        }
    }

    private func animation(for style: UserBubbleSendAnimationStyle) -> Animation {
        switch style {
        case .softPop:
            .spring(response: 0.36, dampingFraction: 0.72, blendDuration: 0.06)
        case .floatUp:
            .spring(response: 0.40, dampingFraction: 0.90, blendDuration: 0.04)
        case .lively:
            .snappy(duration: 0.32, extraBounce: 0.10)
        }
    }
}

private struct UserBubbleFloatUpPresentedKey: EnvironmentKey {
    static let defaultValue = true
}

private struct UserBubbleFloatUpFadeAnimationEnabledKey: EnvironmentKey {
    static let defaultValue = false
}

private extension EnvironmentValues {
    var userBubbleFloatUpPresented: Bool {
        get { self[UserBubbleFloatUpPresentedKey.self] }
        set { self[UserBubbleFloatUpPresentedKey.self] = newValue }
    }

    var userBubbleFloatUpFadeAnimationEnabled: Bool {
        get { self[UserBubbleFloatUpFadeAnimationEnabledKey.self] }
        set { self[UserBubbleFloatUpFadeAnimationEnabledKey.self] = newValue }
    }
}

private struct UserBubbleFloatUpBubbleFadeModifier: ViewModifier {
    @Environment(\.userBubbleFloatUpPresented) private var isPresented
    @Environment(\.userBubbleFloatUpFadeAnimationEnabled) private var isAnimationEnabled

    func body(content: Content) -> some View {
        content
            .opacity(isPresented ? 1 : 0.78)
            .animation(
                isAnimationEnabled ? .easeOut(duration: 0.14) : nil,
                value: isPresented
            )
    }
}

private struct UserBubbleFloatUpSendAnimationModifier: ViewModifier {
    private struct TaskKey: Hashable {
        let requestID: UUID?
        let isEnabled: Bool
        let reduceMotion: Bool
    }

    @Environment(\.nativeChatSendOffset) private var sendOffset
    @Environment(\.nativeChatReadingSendOffset) private var readingSendOffset
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isPresented: Bool
    @State private var latchedRequestID: UUID?
    @State private var beginsEmptyTranscript: Bool

    let isEnabled: Bool
    let onStarted: (UUID) -> Void

    init(
        request: UserBubbleSendAnimationRequest?,
        isEnabled: Bool,
        onStarted: @escaping (UUID) -> Void
    ) {
        let requestID: UUID? = request?.style == .floatUp ? request?.id : nil
        self.isEnabled = isEnabled
        self.onStarted = onStarted
        _isPresented = State(initialValue: requestID == nil || !isEnabled)
        _latchedRequestID = State(initialValue: requestID)
        _beginsEmptyTranscript = State(
            initialValue: requestID != nil && request?.beginsEmptyTranscript == true
        )
    }

    private var effectivePresented: Bool {
        isPresented || !isEnabled || reduceMotion
    }

    private var taskKey: TaskKey {
        TaskKey(
            requestID: latchedRequestID,
            isEnabled: isEnabled,
            reduceMotion: reduceMotion
        )
    }

    func body(content: Content) -> some View {
        Group {
            if let offset = readingSendOffset {
                let shown = effectivePresented
                content
                    .environment(\.userBubbleFloatUpPresented, shown)
                    .environment(\.userBubbleFloatUpFadeAnimationEnabled, isEnabled && !reduceMotion)
                    .offset(y: shown ? 0 : offset)
                    .task(id: taskKey) { await startIfNeeded() }
            } else if beginsEmptyTranscript {
                initialSendContent(content)
            } else {
                ordinarySendContent(content)
            }
        }
            .onAppear {
                guard beginsEmptyTranscript, !isEnabled || reduceMotion,
                      let requestID = latchedRequestID else { return }
                revealAndConsume(requestID)
            }
            .onChange(of: isEnabled) { _, enabled in
                guard !enabled, let requestID = latchedRequestID else { return }
                revealAndConsume(requestID)
            }
            .onChange(of: reduceMotion) { _, shouldReduce in
                guard shouldReduce, let requestID = latchedRequestID else { return }
                revealAndConsume(requestID)
            }
            .onDisappear {
                guard let requestID = latchedRequestID else { return }
                // A retired/reused row must never return partially presented.
                revealAndConsume(requestID)
            }
    }

    private func initialSendContent(_ content: Content) -> some View {
        // The empty transcript now stays mounted to preserve its system top
        // edge. Give only the new user row its own first appearance, independent
        // of collection insertion and keyboard transactions. One timeline owns
        // movement, fade and completion; the ordinary 18-point entrance is not
        // layered underneath. 64 points approximates the old phone reference's
        // visible first-send travel; it is not a viewport compensation value.
        content
            .environment(\.userBubbleFloatUpPresented, true)
            .environment(\.userBubbleFloatUpFadeAnimationEnabled, false)
            .offset(y: effectivePresented ? 0 : 64)
            .opacity(effectivePresented ? 1 : 0)
            .onAppear {
                guard let requestID = latchedRequestID, !isPresented else { return }
                // Finish the host's initial update before changing its state.
                // Starting synchronously in onAppear can coalesce both states
                // into the insertion and report an immediate completion.
                DispatchQueue.main.async {
                    guard latchedRequestID == requestID, !isPresented else { return }
                    guard isEnabled, !reduceMotion else {
                        revealAndConsume(requestID)
                        return
                    }
                    withAnimation(.smooth(duration: 0.32), completionCriteria: .removed) {
                        isPresented = true
                    } completion: {
                        consume(requestID)
                    }
                }
            }
    }

    private func ordinarySendContent(_ content: Content) -> some View {
        content
            .environment(\.userBubbleFloatUpPresented, effectivePresented)
            .environment(
                \.userBubbleFloatUpFadeAnimationEnabled,
                isEnabled && !reduceMotion
            )
            .offset(y: effectivePresented ? 0 : (sendOffset ?? 18))
            .task(id: taskKey) {
                await startIfNeeded()
            }
    }

    @MainActor
    private func startIfNeeded() async {
        guard let requestID = latchedRequestID, !isPresented else { return }
        guard isEnabled, !reduceMotion else {
            revealAndConsume(requestID)
            return
        }

        do {
            // Let the offset first state reach a separate display turn before
            // starting the movement, so insertion work cannot swallow frame 1.
            try await Task.sleep(for: .milliseconds(18))
        } catch {
            return
        }
        guard !Task.isCancelled, isEnabled, !reduceMotion else { return }

        withAnimation(.smooth(duration: readingSendOffset == nil ? 0.26 : 0.44)) {
            isPresented = true
        }

        do {
            // Keep the request latched until the local animation has finished;
            // consuming it synchronously used to refresh the chat on frame 1.
            try await Task.sleep(for: .milliseconds(readingSendOffset == nil ? 280 : 460))
        } catch {
            return
        }
        guard !Task.isCancelled else { return }
        consume(requestID)
    }

    @MainActor
    private func revealAndConsume(_ requestID: UUID) {
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            isPresented = true
        }
        consume(requestID)
    }

    @MainActor
    private func consume(_ requestID: UUID) {
        guard latchedRequestID == requestID else { return }
        latchedRequestID = nil
        onStarted(requestID)
    }
}

private struct UserBubbleLivelyPresentedKey: EnvironmentKey {
    static let defaultValue = true
}

private struct UserBubbleLivelyFadeAnimationEnabledKey: EnvironmentKey {
    static let defaultValue = false
}

private extension EnvironmentValues {
    var userBubbleLivelyPresented: Bool {
        get { self[UserBubbleLivelyPresentedKey.self] }
        set { self[UserBubbleLivelyPresentedKey.self] = newValue }
    }

    var userBubbleLivelyFadeAnimationEnabled: Bool {
        get { self[UserBubbleLivelyFadeAnimationEnabledKey.self] }
        set { self[UserBubbleLivelyFadeAnimationEnabledKey.self] = newValue }
    }
}

private struct UserBubbleLivelyBubbleFadeModifier: ViewModifier {
    @Environment(\.userBubbleLivelyPresented) private var isPresented
    @Environment(\.userBubbleLivelyFadeAnimationEnabled) private var isAnimationEnabled

    func body(content: Content) -> some View {
        content
            .opacity(isPresented ? 1 : 0.46)
            .animation(
                isAnimationEnabled ? .easeOut(duration: 0.12) : nil,
                value: isPresented
            )
    }
}

private struct UserBubbleLivelySendAnimationModifier: ViewModifier {
    private struct TaskKey: Hashable {
        let requestID: UUID?
        let isEnabled: Bool
        let reduceMotion: Bool
    }

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isPresented: Bool
    @State private var latchedRequestID: UUID?

    let isEnabled: Bool
    let onStarted: (UUID) -> Void

    init(
        request: UserBubbleSendAnimationRequest?,
        isEnabled: Bool,
        onStarted: @escaping (UUID) -> Void
    ) {
        let requestID: UUID? = request?.style == .lively ? request?.id : nil
        self.isEnabled = isEnabled
        self.onStarted = onStarted
        _isPresented = State(initialValue: requestID == nil || !isEnabled)
        _latchedRequestID = State(initialValue: requestID)
    }

    private var effectivePresented: Bool {
        isPresented || !isEnabled || reduceMotion
    }

    private var taskKey: TaskKey {
        TaskKey(
            requestID: latchedRequestID,
            isEnabled: isEnabled,
            reduceMotion: reduceMotion
        )
    }

    func body(content: Content) -> some View {
        content
            .environment(\.userBubbleLivelyPresented, effectivePresented)
            .environment(
                \.userBubbleLivelyFadeAnimationEnabled,
                isEnabled && !reduceMotion
            )
            .scaleEffect(
                x: effectivePresented ? 1 : 0.78,
                y: effectivePresented ? 1 : 0.86,
                anchor: .bottomTrailing
            )
            .offset(
                x: effectivePresented ? 0 : 12,
                y: effectivePresented ? 0 : 16
            )
            .task(id: taskKey) {
                await startIfNeeded()
            }
            .onChange(of: isEnabled) { _, enabled in
                guard !enabled, let requestID = latchedRequestID else { return }
                revealAndConsume(requestID)
            }
            .onChange(of: reduceMotion) { _, shouldReduce in
                guard shouldReduce, let requestID = latchedRequestID else { return }
                revealAndConsume(requestID)
            }
            .onDisappear {
                guard let requestID = latchedRequestID else { return }
                // Match Float Up's fail-open lifetime: removing a hosted row must
                // never preserve the compact/translucent pre-animation state.
                revealAndConsume(requestID)
            }
    }

    @MainActor
    private func startIfNeeded() async {
        guard let requestID = latchedRequestID, !isPresented else { return }
        guard isEnabled, !reduceMotion else {
            revealAndConsume(requestID)
            return
        }

        do {
            // Commit the compact origin for one display turn so insertion and
            // send-position work cannot swallow the first visible frame.
            try await Task.sleep(for: .milliseconds(16))
        } catch {
            return
        }
        guard !Task.isCancelled, isEnabled, !reduceMotion else { return }

        withAnimation(.snappy(duration: 0.32, extraBounce: 0.10)) {
            isPresented = true
        }

        do {
            // Keep the request latched through the spring's perceptual end.
            try await Task.sleep(for: .milliseconds(360))
        } catch {
            return
        }
        guard !Task.isCancelled else { return }
        consume(requestID)
    }

    @MainActor
    private func revealAndConsume(_ requestID: UUID) {
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            isPresented = true
        }
        consume(requestID)
    }

    @MainActor
    private func consume(_ requestID: UUID) {
        guard latchedRequestID == requestID else { return }
        latchedRequestID = nil
        onStarted(requestID)
    }
}

// Standalone user rows and batch tails reserve reaction space. Interior batch
// bubbles reserve it only for visible reactions so empty footers do not split
// one user turn apart. The final assistant already has composer clearance.
enum ConversationMessageLayout {
    static let assistantBubbleHorizontalInset: CGFloat = 14
    static let reactionFooterHeight: CGFloat = 32
    static let reactionTopInset: CGFloat = 6
}

private extension HorizontalAlignment {
    enum ActionSymbolLeading: AlignmentID {
        static func defaultValue(in dimensions: ViewDimensions) -> CGFloat { dimensions[.leading] }
    }

    static let actionSymbolLeading = HorizontalAlignment(ActionSymbolLeading.self)
}

// Wrap whole controls so a version selector or reaction chip always stays together.
private struct MessageFooterFlowLayout: Layout {
    let alignTrailing: Bool
    var itemSpacing: CGFloat = 6
    var wraps = true
    private let lineSpacing: CGFloat = 6

    struct Row {
        var endIndex: Int
        var width: CGFloat
        var height: CGFloat
    }

    struct Cache {
        var sizes: [CGSize]
        let symbolInsets: [CGFloat]
        var proposedWidth: CGFloat?
        var itemSpacing: CGFloat?
        var rows: [Row] = []
        var contentSize = CGSize.zero
    }

    func makeCache(subviews: Subviews) -> Cache {
        if alignTrailing {
            return Cache(sizes: [], symbolInsets: [])
        }
        let dimensions = subviews.map { $0.dimensions(in: .unspecified) }
        return Cache(sizes: dimensions.map { CGSize(width: $0.width, height: $0.height) },
                     symbolInsets: dimensions.map { $0[.actionSymbolLeading] })
    }

    private func arrange(width: CGFloat, subviews: Subviews, cache: inout Cache) {
        guard cache.proposedWidth != width || cache.itemSpacing != itemSpacing else { return }
        cache.proposedWidth = width
        cache.itemSpacing = itemSpacing
        if alignTrailing {
            // Measure a wrapped chip at its display width so the next message
            // starts below the last line of emoji.
            cache.sizes = subviews.map { chip in
                let ideal = chip.sizeThatFits(.unspecified)
                guard ideal.width > width else { return ideal }
                return chip.sizeThatFits(ProposedViewSize(width: width, height: nil))
            }
        }
        cache.rows.removeAll(keepingCapacity: true)
        for (index, size) in cache.sizes.enumerated() {
            if let last = cache.rows.indices.last,
               cache.rows[last].width + itemSpacing + size.width <= width {
                cache.rows[last].endIndex = index + 1
                cache.rows[last].width += itemSpacing + size.width
                cache.rows[last].height = max(cache.rows[last].height, size.height)
            } else {
                cache.rows.append(Row(endIndex: index + 1, width: size.width, height: size.height))
            }
        }
        cache.contentSize = .zero
        for row in cache.rows {
            cache.contentSize.width = max(cache.contentSize.width, row.width)
            cache.contentSize.height += row.height
        }
        cache.contentSize.height += CGFloat(max(0, cache.rows.count - 1)) * lineSpacing
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) -> CGSize {
        arrange(width: wraps ? (proposal.width ?? .infinity) : .infinity, subviews: subviews, cache: &cache)
        let width = alignTrailing ? (proposal.width ?? cache.contentSize.width) : cache.contentSize.width
        return CGSize(width: width, height: cache.contentSize.height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) {
        arrange(width: wraps ? bounds.width : .infinity, subviews: subviews, cache: &cache)
        var start = 0
        var y = bounds.minY
        for row in cache.rows {
            // Align the ink to the text column while moving the full tap targets together.
            var x = alignTrailing ? bounds.maxX - row.width : bounds.minX - cache.symbolInsets[start]
            for index in start..<row.endIndex {
                let size = cache.sizes[index]
                subviews[index].place(at: CGPoint(x: x, y: y + (row.height - size.height) / 2),
                                      anchor: .topLeading, proposal: ProposedViewSize(size))
                x += size.width + itemSpacing
            }
            start = row.endIndex
            y += row.height + lineSpacing
        }
    }
}

private struct MessageRow: View {
    @Environment(\.markdownViewportSlice) private var markdownViewportSlice
    let layoutMetrics: ChatLayoutMetrics
    @Environment(AppModel.self) private var model
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var assistantEditorProfile: AssistantProfile? = nil
    @State private var assistantAttachmentsExpanded = false
    let message: ChatMessage
    let isConversationTail: Bool
    let continuesUserBatch: Bool
    let hasFollowingUserBatch: Bool
    let citationSources: [MessageCitationSource]
    let isGroupMessage: Bool
    let versionFlashContext: VersionFlashTextContext?
    var allowsTextSelection = true
    let contentMutationBridge: MessageContentMutationBridge
    let userSendAnimationRequest: UserBubbleSendAnimationRequest?
    let userSendAnimationEnabled: Bool
    let onUserSendAnimationStarted: (UUID) -> Void
    let onReaction: (ChatMessage, CGPoint) -> Void
    let onUserReaction: (ChatMessage, String?) -> Void
    let onMenuAction: (ChatMessage, MessageMenuAction) -> Void
    let onEdit: (ChatMessage) -> Void
    let onRegenerate: (ChatMessage) -> Void
    let onStreamingReasoningCollapseChanged: (UUID, UUID, Bool) -> Void
    let onSelectVersion: (ChatMessage, ChatMessage) -> Void

    private var createdTimeText: String {
        message.createdAt.formatted(date: .omitted, time: .shortened)
    }

    private var hasUserMetadata: Bool {
        model.preferences.showUserName || model.preferences.showUserTimestamp
    }

    private var hasAssistantMetadata: Bool {
        model.preferences.showModelName
            || model.preferences.showModelTimestamp
            || model.preferences.showProviderInChatMessage
    }

    private var assistantWaitingIndicator: some View {
        let waitsForSendArrival =
            model.pendingUserMessageSendPositionRequest?.conversationID == message.conversationID
            || model.pendingUserBubbleSendAnimation?.conversationID == message.conversationID
        // Keep the real indicator's size from the first layout. Existing send
        // positioning and entrance completion only reveal it; they never insert
        // another row or change its height. A reply that arrives sooner retains
        // the ordinary text/reasoning/tool presentation path.
        return HStack(spacing: 8) {
            ProgressView().controlSize(.small).tint(Color(uiColor: .secondaryLabel))
            DocumentReadingProgressLabel(messageID: message.id)
        }
            .opacity(waitsForSendArrival ? 0 : 1)
            .animation(nil, value: waitsForSendArrival)
            .accessibilityHidden(waitsForSendArrival)
    }

    private var assistantUsesWideTextLayout: Bool {
        (isGroupMessage && !model.preferences.groupChatForceAssistantBubble)
            || assistantBubbleStyle.usesWideTextLayout(opacity: assistantBubbleOpacity)
    }

    private var nativeLinks: [MessageCitationSource] {
        citationSources.filter { $0.nativeReferenceIDs != nil }
    }

    private var inlineActions: [ToolEvent] {
        guard message.isStreaming else { return message.toolEvents }
        return message.toolEvents + (model.toolHints[message.id] ?? []) + (model.generationHints[message.id] ?? [])
    }

    private var assistantAttachments: (searchImages: [MessageAttachment], other: [MessageAttachment]) {
        var grouped = message.attachments.reduce(into: (searchImages: [MessageAttachment](), other: [MessageAttachment]())) { result, attachment in
            // Generated files render beside their owning tool, just like inline
            // images. Retain the header fallback for older/unpaired attachments.
            if attachment.kind == .file, attachment.metadata["source"] == ReplyFileRequest.source,
               markdownViewportSlice == nil, let owner = attachment.metadata["inline_owner"],
               message.toolEvents.contains(where: { $0.metadata["file_batch"] == owner }) {
                return
            }
            if attachment.kind == .image && attachment.metadata["source"] == "web_search_image" {
                result.searchImages.append(attachment)
            } else {
                result.other.append(attachment)
            }
        }
        if message.isStreaming, let slots = model.streamingSearchImageSlots[message.id] {
            let downloaded = grouped.searchImages
            grouped.searchImages = slots.map { slot in
                downloaded.first { $0.metadata["search_image_id"] == slot.metadata["search_image_id"] } ?? slot
            }
        }
        // Reserve the same 50pt header while the first output thumbnail is pending.
        if !grouped.other.contains(where: \.isGeneratedReplyImage),
           let event = inlineActions.first(where: {
               ($0.status == .pending || $0.status == .running) &&
               ["external_image_generation", "native_image_generation"].contains($0.metadata["source"] ?? "")
           }) {
            grouped.other.append(MessageAttachment(id: event.id, kind: .image, metadata: [
                "source": "external_image_generation", "inline_header": "waiting"
            ]))
        }
        return grouped
    }

    var body: some View {
        let messageFontSize = 18 * CGFloat(model.preferences.chatFontScale)
        VStack(alignment: message.role == .user ? .trailing : .leading, spacing: 0) {
            HStack(alignment: .top, spacing: 10) {
            if message.role == .user {
                Spacer(minLength: model.preferences.showUserAvatar ? 24 : 54)
                HStack(alignment: .top, spacing: 10) {
                    VStack(alignment: .trailing, spacing: 6) {
                        if hasUserMetadata && !continuesUserBatch {
                            HStack(spacing: 6) {
                                if model.preferences.showUserName {
                                    Text(model.userProfile.nickname)
                                }
                                if model.preferences.showUserTimestamp {
                                    Text(createdTimeText)
                                }
                            }
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(.tertiary)
                        }
                        if !message.attachments.isEmpty {
                            MessageAttachmentsView(
                                attachments: message.attachments,
                                sourceMessageID: message.id,
                                collapsesImages: true,
                                collapsedImagesAreExcludedFromHistory: true,
                                scrollsMultipleImagesHorizontally: true,
                                imagesExpanded: Binding(
                                    get: { message.historicalImagesCollapsed != true },
                                    set: { expanded in
                                        model.setHistoricalImagesCollapsed(
                                            !expanded,
                                            for: message.id
                                        )
                                    }
                                )
                            )
                            .modifier(userNativeContextMenu)
                        }
                        if !message.text.isEmpty {
                            userMessageBubble(
                                text: message.text,
                                messageFontSize: messageFontSize,
                                isStreaming: message.isStreaming
                            )
                        }
                        if message.isPendingUserSend == true && !hasFollowingUserBatch {
                            Text(L10n.lookup("待发送"))
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .modifier(UserBubbleFloatUpBubbleFadeModifier())
                    .modifier(UserBubbleLivelyBubbleFadeModifier())
                    .modifier(
                        UserBubbleSendAnimationModifier(
                            style: .softPop,
                            request: userSendAnimationRequest,
                            isEnabled: userSendAnimationEnabled,
                            onStarted: onUserSendAnimationStarted
                        )
                    )
                    .modifier(
                        UserBubbleLivelySendAnimationModifier(
                            request: userSendAnimationRequest,
                            isEnabled: userSendAnimationEnabled,
                            onStarted: onUserSendAnimationStarted
                        )
                    )
                    if model.preferences.showUserAvatar {
                        if continuesUserBatch {
                            Color.clear.frame(width: 30, height: 30)
                                .accessibilityHidden(true)
                        } else {
                            UserProfileAvatarView(profile: model.userProfile, size: 30)
                        }
                    }
                }
                .modifier(
                    UserBubbleFloatUpSendAnimationModifier(
                        request: userSendAnimationRequest,
                        isEnabled: userSendAnimationEnabled,
                        onStarted: onUserSendAnimationStarted
                    )
                )
            } else {
                let assistant = model.displayAssistant(for: message)
                let attachments = assistantAttachments
                if assistantUsesWideTextLayout {
                    VStack(alignment: .leading, spacing: 8) {
                        if markdownViewportSlice?.isFirst != false && (model.preferences.showModelIcon || hasAssistantMetadata) {
                            HStack(spacing: 10) {
                                if model.preferences.showModelIcon {
                                    assistantSettingsButton(for: assistant)
                                }

                                if hasAssistantMetadata {
                                    HStack(spacing: 6) {
                                        if model.preferences.showModelName {
                                            Text(assistant.useAssistantName ? assistant.name : model.modelTitle(for: assistant))
                                                .fontWeight(.semibold)
                                        }
                                        if model.preferences.showProviderInChatMessage,
                                           let providerTitle = model.providerTitle(for: message) {
                                            Text(providerTitle)
                                        }
                                        if model.preferences.showModelTimestamp {
                                            Text(createdTimeText)
                                        }
                                    }
                                    .font(.system(size: 12, weight: .medium))
                                    .foregroundStyle(.secondary)
                                }
                                Spacer(minLength: 0)
                            }
                        }

                        ForEach(message.reasoningSegments) { segment in
                            ReasoningCard(
                                message: message,
                                segment: segment,
                                allowsTextSelection: allowsTextSelection,
                                startsCollapsed:
                                    model.preferences.fullyCollapseThinking,
                                onStreamingCollapseChanged:
                                    onStreamingReasoningCollapseChanged
                            )
                        }
                        if !attachments.other.isEmpty {
                            MessageAttachmentsView(
                                attachments: attachments.other,
                                generatedMessageID: message.id,
                                alignment: .leading,
                                collapsesImages: true,
                                imagesExpanded: $assistantAttachmentsExpanded
                            )
                        }
                        if let search = message.nativeSearch, markdownViewportSlice?.isFirst != false {
                            NativeSearchRow(summary: search, links: nativeLinks, isStreaming: message.isStreaming).id(message.id)
                        }
                        if message.text.isEmpty && message.isStreaming && attachments.searchImages.isEmpty && message.reasoningSegments.isEmpty && inlineActions.isEmpty {
                            if message.nativeSearch?.phase != .searching { assistantWaitingIndicator }
                        } else if !message.text.isEmpty || !message.isStreaming || !attachments.searchImages.isEmpty || !inlineActions.isEmpty {
                            assistantReplyBody(searchImages: attachments.searchImages,
                                               messageFontSize: messageFontSize, wide: true)
                        }
                        if markdownViewportSlice?.isLast != false, model.preferences.showTokenUsage, !message.isStreaming,
                           let usage = message.tokenUsage, let summary = TokenUsageFormatter.summary(usage) {
                            Text(summary)
                                .font(.system(size: 11))
                                .foregroundStyle(.tertiary)
                                .padding(.top, 1)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    Spacer(minLength: 0)
                } else {
                    if model.preferences.showModelIcon {
                        assistantSettingsButton(for: assistant)
                    }

                    VStack(alignment: .leading, spacing: 7) {
                        if hasAssistantMetadata {
                            HStack(spacing: 6) {
                                if model.preferences.showModelName {
                                    Text(assistant.useAssistantName ? assistant.name : model.modelTitle(for: assistant))
                                        .fontWeight(.semibold)
                                }
                                if model.preferences.showProviderInChatMessage,
                                   let providerTitle = model.providerTitle(for: message) {
                                    Text(providerTitle)
                                }
                                if model.preferences.showModelTimestamp {
                                    Text(createdTimeText)
                                }
                            }
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(.secondary)
                        }
                        ForEach(message.reasoningSegments) { segment in
                            ReasoningCard(
                                message: message,
                                segment: segment,
                                allowsTextSelection: allowsTextSelection,
                                startsCollapsed:
                                    model.preferences.fullyCollapseThinking,
                                onStreamingCollapseChanged:
                                    onStreamingReasoningCollapseChanged
                            )
                        }
                        if !attachments.other.isEmpty {
                            MessageAttachmentsView(
                                attachments: attachments.other,
                                generatedMessageID: message.id,
                                alignment: .leading,
                                collapsesImages: true,
                                imagesExpanded: $assistantAttachmentsExpanded
                            )
                        }
                        if let search = message.nativeSearch, markdownViewportSlice?.isFirst != false {
                            NativeSearchRow(summary: search, links: nativeLinks, isStreaming: message.isStreaming).id(message.id)
                        }
                        if message.text.isEmpty && message.isStreaming && attachments.searchImages.isEmpty && message.reasoningSegments.isEmpty && inlineActions.isEmpty {
                            if message.nativeSearch?.phase != .searching { assistantWaitingIndicator }
                        } else if !message.text.isEmpty || !message.isStreaming || !attachments.searchImages.isEmpty || !inlineActions.isEmpty {
                            assistantReplyBody(searchImages: attachments.searchImages,
                                               messageFontSize: messageFontSize, wide: false)
                        }
                        if model.preferences.showTokenUsage, !message.isStreaming,
                           let usage = message.tokenUsage, let summary = TokenUsageFormatter.summary(usage) {
                            Text(summary)
                                .font(.system(size: 11))
                                .foregroundStyle(.tertiary)
                                .padding(.top, 1)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    Spacer(minLength: 18)
                }
            }
            }
            .frame(maxWidth: .infinity)

            if message.role == .assistant,
               message.status == .interrupted || message.status == .failed {
                MessageInterruptionDetails(reason: message.interruptionReason)
                    .id(message.id)
                    .padding(.top, 6)
            }

            if markdownViewportSlice?.isLast != false, message.role != .user, hasVisibleReaction {
                HStack(spacing: 0) {
                    if message.role == .user { Spacer(minLength: 0) }
                    HStack(spacing: 6) {
                        MessageReactionChips(message: message, maximumWidth: layoutMetrics.userTextMaxWidth)
                    }
                        .fixedSize(horizontal: true, vertical: true)
                    if message.role != .user { Spacer(minLength: 0) }
                }
                .padding(.leading, reactionLeadingInset)
                .padding(.trailing, reactionTrailingInset)
                .padding(.top, 6)
                .zIndex(1)
            }

            if markdownViewportSlice?.isLast != false, message.role == .assistant {
                VStack(spacing: 0) {
                    if shouldShowInlineActions {
                        HStack(spacing: 6) {
                            MessageInlineActionsBar(
                                message: message,
                                onReaction: onReaction,
                                onMenuAction: onMenuAction,
                                onEdit: onEdit,
                                onRegenerate: onRegenerate,
                                onSelectVersion: onSelectVersion
                            )
                            Spacer(minLength: max(0, 40 - assistantContentLeadingInset))
                        }
                        .padding(.leading, assistantTextLeadingInset)
                        .padding(.top, hasVisibleReaction ? 8 : 6)
                    }
                }
                // Keep the opacity host across the last stream update. History starts at full opacity.
                .animation(message.status == .complete && !reduceMotion ? .easeOut(duration: 0.18) : nil) { footer in
                    footer.opacity(message.isStreaming ? 0.24 : 1)
                }
            }
            if message.role == .user { userReactionFooter }
        }
        .frame(maxWidth: .infinity)
        .padding(.bottom, markdownViewportSlice?.isLast != false && message.role != .user && !isConversationTail
                 ? ConversationMessageLayout.reactionFooterHeight : 0)
        .background {
            if message.role == .assistant,
               !message.isStreaming,
               model.preferences.assistantBlankLongPressReactionEnabled {
                MessageBlankLongPressSurface { location in
                    guard DrawerInlineActionTapGate.allowsAction else { return }
                    onReaction(message, location)
                }
            }
        }
        .sheet(item: $assistantEditorProfile) { assistant in
            AssistantEditorView(profile: assistant) { saved in
                model.upsertAssistant(saved)
            }
        }
    }

    private func assistantReplyBody(searchImages: [MessageAttachment], messageFontSize: CGFloat, wide: Bool) -> some View {
        let blocks = markdownViewportSlice == nil
            ? SearchImageLayout.blocks(text: message.text, segments: assistantTextSegments,
                images: searchImages, streaming: message.isStreaming,
                events: inlineActions, generated: message.attachments.filter(\.isGeneratedReplyImage))
            : [.text(message.text)]
        return VStack(alignment: .leading, spacing: CGFloat(model.preferences.effectiveChatBubbleSpacing)) {
            ForEach(Array(blocks.enumerated()), id: \.offset) { index, block in
                switch block {
                case .text(let text):
                    let markdown = assistantMessageMarkdown(
                        text: text, messageFontSize: messageFontSize,
                        segmentIndex: index, segmentCount: blocks.count
                    )
                    .foregroundStyle(chatTextColor(for: .assistant) ?? Color.primary)
                    if wide {
                        markdown
                    } else {
                        markdown
                            .padding(.horizontal, ConversationMessageLayout.assistantBubbleHorizontalInset)
                            .padding(.vertical, 10)
                            .background(
                                ChatBubbleSurface(
                                    style: assistantBubbleStyle, baseColor: assistantBubbleColor,
                                    opacity: assistantBubbleOpacity,
                                    liquidGlassOpacity: model.preferences.liquidGlassBubbleOpacity,
                                    appleGlassOpacity: model.preferences.appleGlassBubbleOpacity,
                                    cornerRadius: 17
                                )
                                .allowsHitTesting(false)
                            )
                    }
                case .gallery(let images):
                    MessageAttachmentsView(attachments: images, alignment: .leading)
                        .padding(.vertical, 2)
                case .tools(let actions):
                    if actions.contains(where: { $0.metadata["file_batch"] != nil }) {
                        ForEach(actions) { event in
                            ToolEventsCard(toolEvents: [event])
                            if let batch = event.metadata["file_batch"] {
                                let files = message.attachments.filter {
                                    $0.metadata["source"] == ReplyFileRequest.source && $0.metadata["inline_owner"] == batch
                                }
                                if !files.isEmpty {
                                    MessageAttachmentsView(attachments: files, generatedMessageID: message.id, alignment: .leading)
                                }
                            }
                        }
                    } else {
                        ToolEventsCard(toolEvents: actions)
                    }
                case .generation(let event, let results):
                    if event.status == .failed {
                        ToolEventsCard(toolEvents: [event])
                    } else if !results.isEmpty {
                        MessageAttachmentsView(attachments: results, alignment: .leading)
                            .padding(.vertical, 2)
                    } else if event.status != .complete {
                        let slot = MessageAttachment(id: event.id, kind: .image, metadata: [
                            "source": "external_image_generation",
                            "inline_stage": event.status == .pending ? "准备生成图片…" : "正在生成图片…"
                        ])
                        MessageAttachmentsView(attachments: [slot], alignment: .leading)
                            .padding(.vertical, 2)
                    }
                }
            }
            if !message.isStreaming, markdownViewportSlice?.isLast != false, message.nativeSearch != nil {
                NativeSearchReferences(links: nativeLinks, text: message.text, markdown: model.preferences.enableAssistantMarkdown)
            }
        }
        .padding(.top, wide && markdownViewportSlice?.isFirst != false ? 2 : 0)
        .padding(.bottom, wide && markdownViewportSlice?.isLast != false ? 2 : 0)
    }

    private func textColors(for text: String, streaming: Bool) -> AssistantTextColors? {
        guard model.preferences.enableAssistantMarkdown,
              markdownViewportSlice != nil || text.utf8.contains(123) else { return nil }
        let colors = AssistantTextColors(enabled: model.preferences.aiTextColorsEnabled, streaming: streaming)
        guard colors.enabled, !assistantUsesWideTextLayout else { return colors }
        let argb = usesGroupBubbleAppearance
            ? message.groupID.flatMap { model.preferences.groupAssistantBubbleColors[$0] }
            : model.preferences.assistantChatBubbleColorARGB
        guard let argb else { return colors }
        let opacity: Double
        switch assistantBubbleStyle {
        case .solid: opacity = max(0.72, assistantBubbleOpacity)
        case .defaultStyle, .frosted, .glossy: opacity = assistantBubbleOpacity
        default: return colors
        }
        return colors.onBubble(argb, opacity: opacity, dark: colorScheme == .dark)
    }

    private func assistantMessageMarkdown(
        text: String,
        messageFontSize: CGFloat,
        segmentIndex: Int,
        segmentCount: Int
    ) -> MessageMarkdownView {
        MessageMarkdownView(
            text: model.preferences.enableAssistantMarkdown ? text : AssistantTextColors.plain(text),
            fontSize: messageFontSize,
            lineSpacing: CGFloat(model.preferences.assistantMessageLineSpacing),
            listItemSpacing: CGFloat(model.preferences.assistantMarkdownListItemSpacing),
            blockSpacingScale: CGFloat(model.preferences.assistantMarkdownBlockSpacingScale),
            isStreaming: message.isStreaming && segmentIndex == segmentCount - 1,
            fitsSingleLineBubble: !assistantUsesWideTextLayout,
            rendersMarkdown: model.preferences.enableAssistantMarkdown,
            assistantColors: textColors(for: text, streaming: message.isStreaming && segmentIndex == segmentCount - 1),
            htmlRunnerEnabled: model.preferences.htmlRunnerEnabled,
            htmlRunnerAllowCurrentChat: model.preferences.htmlRunnerAllowCurrentChat,
            htmlRunnerConversationID: message.conversationID,
            autoCollapseCodeBlock: model.preferences.autoCollapseCodeBlock,
            collapsedCodeLineLimit: model.preferences.autoCollapseCodeBlockLines,
            codeBlockAppearance: model.preferences.codeBlockAppearance,
            allowsTextSelection: allowsTextSelection,
            prefersUnifiedNativeSelection: true,
            foregroundColor: chatTextColor(for: .assistant) ?? Color(uiColor: .label),
            largeHeadingColor: Color(argb: model.preferences.assistantLargeHeadingColorARGB),
            smallHeadingColor: Color(argb: model.preferences.assistantSmallHeadingColorARGB),
            selectionTintColor: Color(uiColor: model.themeTextSelectionUIColor),
            fontName: model.preferences.appFontPostScriptName,
            versionFlashContext: versionFlashContext,
            versionFlashSegmentIndex: segmentIndex,
            citationSources: citationSources,
            contentMutationContext: contentMutationBridge.context(
                region: .messageText(segmentIndex)
            )
        )
    }

    private func assistantSettingsButton(for assistant: AssistantProfile) -> some View {
        Button {
            guard DrawerInlineActionTapGate.allowsAction else { return }
            model.performCardHaptic()
            assistantEditorProfile = assistant
        } label: {
            Group {
                if assistant.useAssistantAvatar {
                    AssistantAvatarView(profile: assistant, size: 30)
                } else {
                    ZStack {
                        Circle().fill(Color.accentColor.opacity(0.10))
                        Image(systemName: "sparkles")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(Color.accentColor)
                    }
                    .frame(width: 30, height: 30)
                }
            }
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(L10n.format("打开%@的设定", [String(describing: assistant.name)]))
        .accessibilityHint(L10n.lookup("编辑当前消息所属的助手"))
    }

    private var shouldShowInlineActions: Bool {
        guard !message.isStreaming else { return false }
        switch message.role {
        case .assistant:
            let hasConfiguredAction = model.preferences.assistantMessageActionOrder.contains {
                !model.preferences.hiddenAssistantMessageActions.contains($0)
            }
            let hasText = !message.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            let hasNonTextContent = !message.reasoningSegments.isEmpty
                || !message.toolEvents.isEmpty || !message.attachments.isEmpty
            let isTerminalInterruption: Bool
            switch message.status {
            case .cancelled, .interrupted, .failed:
                isTerminalInterruption = true
            case .complete, .streaming:
                isTerminalInterruption = false
            }
            // Version navigation remains useful even if regeneration was stopped
            // before visible text arrived. Terminal empty replies also keep their
            // configured actions. Completed reasoning/tool/image-only replies also
            // need a way to regenerate or delete; text-only actions disable themselves.
            // Resolve local eligibility first so ordinary completed rows do not
            // observe the entire message store just to show their action bar.
            return (hasConfiguredAction && (hasText || hasNonTextContent || isTerminalInterruption))
                || model.hasMultipleVersions(for: message)
        case .user:
            return false
        default:
            return false
        }
    }

    @ViewBuilder
    private var userReactionFooter: some View {
        let versions = message.isUserEditVersion == true
            ? model.versions(for: message.id, in: message.conversationID) : []
        if hasVisibleReaction || versions.count > 1 {
            VStack(alignment: .trailing, spacing: 4) {
                if versions.count > 1, let index = versions.firstIndex(where: { $0.id == message.id }) {
                    MessageVersionSelector(message: message, versions: versions, index: index, onSelect: onSelectVersion)
                        .disabled(model.isConversationStreaming(message.conversationID))
                }
                if hasVisibleReaction {
                    MessageFooterFlowLayout(alignTrailing: true) {
                        MessageReactionChips(message: message)
                    }
                    .frame(width: layoutMetrics.userTextMaxWidth, alignment: .trailing)
                }
            }
            .frame(maxWidth: layoutMetrics.userTextMaxWidth, alignment: .trailing)
            .padding(.trailing, reactionTrailingInset)
            .padding(.top, ConversationMessageLayout.reactionTopInset)
            .frame(minHeight: ConversationMessageLayout.reactionFooterHeight, alignment: .top)
        } else if !hasFollowingUserBatch {
            // Measure the same chip before a reaction arrives. Its emoji follows
            // Dynamic Type, so the original fixed 32-point slot can be too short.
            MessageReactionChips(message: message, isLayoutPlaceholder: true)
                .padding(.top, ConversationMessageLayout.reactionTopInset)
                .frame(minHeight: ConversationMessageLayout.reactionFooterHeight, alignment: .top)
                .accessibilityHidden(true)
                .allowsHitTesting(false)
        }
    }

    private var hasVisibleReaction: Bool {
        message.reactions.userReaction != nil
            || (model.preferences.aiMessageReactionsEnabled && message.reactions.assistantReaction != nil)
    }

    private var reactionLeadingInset: CGFloat {
        guard message.role != .user else { return 0 }
        return assistantContentLeadingInset + 8
    }

    private var assistantContentLeadingInset: CGFloat {
        !assistantUsesWideTextLayout && model.preferences.showModelIcon ? 40 : 0
    }

    private var assistantTextLeadingInset: CGFloat {
        assistantContentLeadingInset + (assistantUsesWideTextLayout || message.text.isEmpty
            ? 0 : ConversationMessageLayout.assistantBubbleHorizontalInset)
    }

    private var reactionTrailingInset: CGFloat {
        guard message.role == .user else { return 0 }
        return model.preferences.showUserAvatar ? 40 : 0
    }

    private var userNativeContextMenu: UserMessageNativeContextMenuModifier {
        UserMessageNativeContextMenuModifier(
            message: message,
            onSelectReaction: { reaction in
                onUserReaction(message, reaction)
            },
            onRegenerate: {
                onRegenerate(message)
            },
            onEdit: {
                onEdit(message)
            },
            onMenuAction: { action in
                onMenuAction(message, action)
            }
        )
    }

    @ViewBuilder
    private func userMessageBubble(
        text: String,
        messageFontSize: CGFloat,
        isStreaming: Bool
    ) -> some View {
        let markdown = MessageMarkdownView(
            text: text,
            fontSize: messageFontSize,
            lineSpacing: 4,
            isUserMessage: true,
            isStreaming: isStreaming,
            rendersMarkdown: model.preferences.enableUserMarkdown,
            htmlRunnerEnabled: model.preferences.htmlRunnerEnabled,
            htmlRunnerAllowCurrentChat: model.preferences.htmlRunnerAllowCurrentChat,
            htmlRunnerConversationID: message.conversationID,
            autoCollapseCodeBlock: model.preferences.autoCollapseCodeBlock,
            collapsedCodeLineLimit: model.preferences.autoCollapseCodeBlockLines,
            codeBlockAppearance: model.preferences.codeBlockAppearance,
            fillsAvailableWidth: false,
            compactMaximumWidth: layoutMetrics.userTextMaxWidth,
            // User-message long press now belongs to one bubble context menu,
            // so this path no longer needs TextKit's native range selection.
            // Keep compact bubbles on SwiftUI's single-pass text layout: the
            // TextKit fit-width host can expose a provisional first frame.
            allowsTextSelection: false,
            prefersUnifiedNativeSelection: false,
            foregroundColor: chatTextColor(for: .user) ?? Color(uiColor: .label),
            linkColor: chatTextColor(for: .user) ?? Color(uiColor: .label),
            fontName: model.preferences.appFontPostScriptName,
            onBlankLongPress: nil,
            contentMutationContext: contentMutationBridge.context(
                region: .messageText(0)
            )
        )
        .foregroundStyle(chatTextColor(for: .user) ?? Color.primary)
        markdown
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .background(userBubbleSurface)
            .modifier(userNativeContextMenu)
    }

    private var userBubbleSurface: some View {
        ChatBubbleSurface(
            style: model.preferences.userChatBubbleStyle,
            baseColor: chatBubbleColor(for: .user),
            opacity: model.preferences.userChatBubbleOpacity,
            liquidGlassOpacity: model.preferences.liquidGlassBubbleOpacity,
            appleGlassOpacity: model.preferences.appleGlassBubbleOpacity,
            cornerRadius: 19
        )
    }

    private enum BubbleRole {
        case user
        case assistant
    }

    private func chatBubbleColor(for role: BubbleRole) -> Color {
        switch role {
        case .user:
            return Color(argb: model.preferences.userChatBubbleColorARGB)
                ?? Color(uiColor: model.themeUserBubbleUIColor)
        case .assistant:
            return Color(argb: model.preferences.assistantChatBubbleColorARGB)
                ?? Color(uiColor: .tertiarySystemBackground)
        }
    }

    private func chatTextColor(for role: BubbleRole) -> Color? {
        switch role {
        case .user:
            return Color(argb: model.preferences.userChatTextColorARGB)
        case .assistant:
            return Color(argb: model.preferences.assistantChatTextColorARGB)
        }
    }

    private var assistantTextSegments: [String] {
        if let segmentation = message.replySegmentation {
            return segmentation.segments(in: message.text)
        }
        guard isGroupMessage,
              model.preferences.chatSegmentedReply,
              !message.isStreaming else {
            return [message.text]
        }
        return HistoricalGroupReplySegmenter.segments(
            messageID: message.id,
            in: message.text,
            maximumSegments: model.preferences.replySegmentLimit
        )
    }

    private var groupAssistantColor: Color? {
        guard isGroupMessage, let assistantID = message.groupID else { return nil }
        return Color(argb: model.preferences.groupAssistantBubbleColors[assistantID])
    }

    private var usesGroupBubbleAppearance: Bool {
        isGroupMessage && model.preferences.groupChatForceAssistantBubble
    }

    private var assistantBubbleStyle: ChatBubbleStyle {
        if isGroupMessage {
            return usesGroupBubbleAppearance
                ? model.preferences.groupChatBubbleStyle
                : .plain
        }
        return model.preferences.assistantChatBubbleStyle
    }

    private var assistantBubbleColor: Color {
        if usesGroupBubbleAppearance {
            return groupAssistantColor
                ?? (colorScheme == .dark ? Color(red: 0.17, green: 0.17, blue: 0.18) : Color(red: 0.93, green: 0.93, blue: 0.94))
        }
        return chatBubbleColor(for: .assistant)
    }

    private var assistantBubbleOpacity: Double {
        if isGroupMessage {
            return usesGroupBubbleAppearance
                ? model.preferences.groupChatBubbleOpacity
                : 0
        }
        return model.preferences.assistantChatBubbleOpacity
    }
}

private struct MessageReactionPickerPresentation: Identifiable {
    let id = UUID()
    let messageID: UUID
    let globalLocation: CGPoint
}

private struct MessageSheetPresentation: Identifiable {
    enum Kind {
        case details(MessageDetailsSnapshot)
        case share
        case edit
    }

    let id = UUID()
    let message: ChatMessage
    let kind: Kind
}

/// Created only while a picker is visible. Animation state belongs to this
/// small overlay, so showing or dismissing it never animates ChatView's state.
private struct MessageReactionPickerOverlay: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isVisible = false
    @State private var isDismissing = false

    let presentation: MessageReactionPickerPresentation
    let message: ChatMessage
    let selectedReaction: String?
    let onSelect: (String) -> Void
    let onMenuAction: (MessageMenuAction) -> Void
    let onMoreRequested: (CGPoint) -> Void
    let onDismiss: () -> Void

    var body: some View {
        GeometryReader { proxy in
            let frame = proxy.frame(in: .global)
            let localX = presentation.globalLocation.x - frame.minX
            let localY = presentation.globalLocation.y - frame.minY
            let pickerWidth = min(350, max(280, proxy.size.width - 24))
            let pickerX = min(max(localX, pickerWidth / 2 + 12), proxy.size.width - pickerWidth / 2 - 12)
            let proposedAbove = localY - 48
            let pickerY = proposedAbove > 86 ? proposedAbove : min(proxy.size.height - 86, localY + 58)

            ZStack {
                Color.black.opacity(isVisible ? 0.06 : 0)
                    .ignoresSafeArea()
                    .contentShape(Rectangle())
                    .onTapGesture { dismiss() }

                MessageReactionPickerBar(
                    message: message,
                    selectedReaction: selectedReaction,
                    onSelect: { reaction in
                        guard !isDismissing else { return }
                        onSelect(reaction)
                        dismiss()
                    },
                    onMenuAction: { action in dismiss(after: { onMenuAction(action) }) },
                    onMoreRequested: { location in dismiss(after: { onMoreRequested(location) }) }
                )
                .frame(width: pickerWidth, height: 58)
                .scaleEffect(reduceMotion || isVisible ? 1 : (isDismissing ? 0.96 : 0.82))
                .opacity(isVisible ? 1 : 0)
                .offset(y: reduceMotion || isVisible ? 0 : 6)
                .position(x: pickerX, y: pickerY)
                .allowsHitTesting(!isDismissing)
            }
            .zIndex(20)
        }
        .onAppear {
            let animation: Animation = reduceMotion
                ? .easeOut(duration: 0.12)
                : .spring(response: 0.30, dampingFraction: 0.78)
            withAnimation(animation) { isVisible = true }
        }
    }

    private func dismiss(after action: @escaping () -> Void = {}) {
        guard !isDismissing else { return }
        isDismissing = true
        withAnimation(.easeOut(duration: 0.14), completionCriteria: .logicallyComplete) {
            isVisible = false
        } completion: {
            action()
            onDismiss()
        }
    }
}

private struct MessageReactionPickerBar: View {
    @Environment(AppModel.self) private var model
    private static let reactions = MessageReactionOptions.all

    let message: ChatMessage
    let selectedReaction: String?
    let onSelect: (String) -> Void
    let onMenuAction: (MessageMenuAction) -> Void
    let onMoreRequested: (CGPoint) -> Void

    var body: some View {
        if #available(iOS 26.0, *) {
            buttons
                .glassEffect(.regular, in: .rect(cornerRadius: 24))
        } else {
            buttons
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 24, style: .continuous)
                        .stroke(Color.primary.opacity(0.10), lineWidth: 0.7)
                }
                .shadow(color: .black.opacity(0.14), radius: 18, y: 7)
        }
    }

    private var buttons: some View {
        HStack(spacing: 3) {
            ForEach(Self.reactions, id: \.self) { reaction in
                Button {
                    onSelect(reaction)
                } label: {
                    Text(reaction)
                        .font(.system(size: selectedReaction == reaction ? 23 : 21))
                        .frame(width: 35, height: 42)
                        .contentShape(Rectangle())
                        .background(
                            selectedReaction == reaction
                                ? Color.accentColor.opacity(0.14)
                                : Color.clear,
                            in: RoundedRectangle(cornerRadius: 12, style: .continuous)
                        )
                }
                .buttonStyle(.plain)
                .accessibilityLabel(L10n.format("回应 %@", [String(describing: reaction)]))
            }

            Divider()
                .frame(height: 26)
                .padding(.horizontal, 2)

            if #available(iOS 17.4, *) {
                GeometryReader { proxy in
                    Button {
                        let frame = proxy.frame(in: .global)
                        onMoreRequested(CGPoint(x: frame.midX, y: frame.midY))
                    } label: {
                        Image(systemName: "ellipsis")
                            .font(.system(size: 17, weight: .medium))
                            .foregroundStyle(.primary)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(L10n.lookup("更多消息操作"))
                }
                .frame(width: 35, height: 42)
            } else {
                NativeMessageMenuButton(
                    items: { messageMenuItems(message, model: model) },
                    allowsPresentation: { DrawerInlineActionTapGate.allowsAction },
                    onSelect: onMenuAction,
                    pointSize: 17, tintColor: .label,
                    accessibilityLabel: L10n.lookup("更多消息操作")
                )
                .frame(width: 35, height: 42)
            }
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 7)
    }
}

private enum MessageReactionOptions {
    static let all = ["❤️", "👍", "🤣", "🥰", "🥹", "🫂", "🎉"]
}

private struct UserMessageNativeContextMenuModifier: ViewModifier {
    @Environment(AppModel.self) private var model
    @State private var moreMenuAnchor = NativeMessageMenuAnchor()
    let message: ChatMessage
    let onSelectReaction: (String?) -> Void
    let onRegenerate: () -> Void
    let onEdit: () -> Void
    let onMenuAction: (MessageMenuAction) -> Void

    func body(content: Content) -> some View {
        let previewShape = RoundedRectangle(cornerRadius: 19, style: .continuous)
        content
            .contentShape(.interaction, previewShape)
            .contentShape(.contextMenuPreview, previewShape)
            .contextMenu {
                UserMessageNativeContextMenuItems(
                    message: message,
                    onSelectReaction: onSelectReaction,
                    onRegenerate: onRegenerate,
                    onEdit: onEdit,
                    onMenuAction: onMenuAction,
                    onMoreRequested: requestMoreMenu
                )
            }
            .menuOrder(.fixed)
            .background(alignment: .bottomTrailing) {
                if #available(iOS 17.4, *) {
                    NativeMessageMenuButton(
                        items: { messageMenuItems(message, model: model) },
                        allowsPresentation: { DrawerInlineActionTapGate.allowsAction },
                        onSelect: onMenuAction,
                        pointSize: 16,
                        tintColor: .label,
                        accessibilityLabel: L10n.lookup("更多"),
                        showsGlyph: false,
                        presentationAnchor: moreMenuAnchor
                    )
                    .frame(width: 28, height: 28)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                }
            }
    }

    private var requestMoreMenu: (() -> Void)? {
        if #available(iOS 17.4, *) {
            return moreMenuAnchor.present
        }
        // Earlier iOS versions have no public programmatic menu presentation.
        return nil
    }
}

private struct UserMessageNativeContextMenuItems: View {
    @Environment(AppModel.self) private var model
    @Environment(\.colorScheme) private var colorScheme
    let message: ChatMessage
    let onSelectReaction: (String?) -> Void
    let onRegenerate: () -> Void
    let onEdit: () -> Void
    let onMenuAction: (MessageMenuAction) -> Void
    let onMoreRequested: (() -> Void)?

    private var textForActions: String {
        message.text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var isConversationStreaming: Bool {
        model.isConversationStreaming(message.conversationID)
    }

    private var liveMessage: ChatMessage {
        model.messages.first(where: { $0.id == message.id }) ?? message
    }

    private var selectedReaction: String? {
        liveMessage.reactions.userReaction
    }

    private var isBookmarked: Bool {
        liveMessage.reactions.bookmarkedAt != nil
    }

    var body: some View {
        Section(message.createdAt.formatted(date: .abbreviated, time: .shortened)) {
            ControlGroup {
                ForEach(MessageReactionOptions.all, id: \.self) { reaction in
                    Button {
                        onSelectReaction(selectedReaction == reaction ? nil : reaction)
                    } label: {
                        Text(reaction)
                    }
                    .accessibilityLabel(
                        selectedReaction == reaction
                            ? L10n.format("移除 %@ 回应", [String(describing: reaction)])
                            : L10n.format("用 %@ 回应", [String(describing: reaction)])
                    )
                }
            }
            .controlGroupStyle(.palette)
            .controlSize(.small)
        }

        Divider()

        Button {
            UIPasteboard.general.string = textForActions
        } label: {
            menuLabel("复制", systemImage: "doc.on.doc")
        }
        .disabled(textForActions.isEmpty)

        Button(action: onRegenerate) {
            menuLabel("重新发送", systemImage: "arrow.clockwise")
        }
        .disabled(isConversationStreaming)

        Button(action: onEdit) {
            menuLabel("编辑", systemImage: "pencil")
        }
        .disabled(isConversationStreaming)

        if let onMoreRequested {
            Button(action: onMoreRequested) {
                menuLabel("更多", systemImage: isBookmarked ? "bookmark.fill" : "ellipsis")
            }
        } else {
            Menu {
                MessageActionsMenuItems(message: message, onSelect: onMenuAction)
            } label: {
                menuLabel("更多", systemImage: isBookmarked ? "bookmark.fill" : "ellipsis")
            }
            .menuOrder(.fixed)
        }
    }

    private func menuLabel(_ title: String, systemImage: String) -> some View {
        Label {
            Text(L10n.lookup(title))
        } icon: {
            Image(uiImage: messageMenuSymbol(systemImage, colorScheme: colorScheme))
        }
    }
}

private struct MessageReactionChips: View {
    @Environment(AppModel.self) private var model
    let message: ChatMessage
    var isLayoutPlaceholder = false
    var maximumWidth: CGFloat?

    @ScaledMetric(relativeTo: .body) private var emojiSize: CGFloat = 16

    @ViewBuilder var body: some View {
        if isLayoutPlaceholder {
            reactionChip("👍") {
                Color.clear.frame(width: 20, height: 20)
            }
            .hidden()
        } else if model.preferences.aiMessageReactionsEnabled,
           let reaction = message.reactions.assistantReaction {
            reactionChip(reaction) {
                AssistantAvatarView(profile: model.assistantReactionAuthor(for: message), size: 20)
            }
        }
        if let reaction = message.reactions.userReaction {
            reactionChip(reaction) {
                UserProfileAvatarView(profile: model.userProfile, size: 20)
            }
        }
    }

    private func reactionChip<Avatar: View>(
        _ reaction: String,
        @ViewBuilder avatar: () -> Avatar
    ) -> some View {
        HStack(spacing: 5) {
            avatar()
            Text(reaction)
                .font(.system(size: message.role == .user ? emojiSize : 16))
                .lineLimit(nil)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(3)
        .frame(maxWidth: reaction.count > 1 ? maximumWidth : nil)
        .background(Color(uiColor: .secondarySystemBackground).opacity(0.84), in: Capsule())
        .overlay(Capsule().stroke(Color.primary.opacity(0.10), lineWidth: 0.7))
    }
}

private struct MessageVersionSelector: View {
    @Environment(AppModel.self) private var model
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.messageInlineActionAdmission) private var actionAdmission
    @ScaledMetric(relativeTo: .body) private var counterSize: CGFloat = 14
    let message: ChatMessage
    let versions: [ChatMessage]
    let index: Int
    let onSelect: (ChatMessage, ChatMessage) -> Void

    private var foregroundColor: Color {
        colorScheme == .dark ? .white.opacity(0.78) : .black.opacity(0.72)
    }

    var body: some View {
        // Give each arrow four extra points toward the counter while preserving glyph positions.
        HStack(spacing: -2) {
            versionButton(systemName: "chevron.left",
                          alignment: .leading,
                          label: L10n.lookup(message.role == .user ? "上一版提问" : "上一版回答"),
                          disabled: index == 0) {
                if versions.indices.contains(index - 1) { onSelect(message, versions[index - 1]) }
            }
            Text("\(index + 1)/\(versions.count)")
                .font(.system(size: (message.role == .user ? counterSize : 14) * model.preferences.messageActionScale,
                              weight: .medium, design: .rounded))
                .foregroundStyle(foregroundColor)
                .monospacedDigit()
                .fixedSize()
                .frame(minWidth: 34 * model.preferences.messageActionScale)
            versionButton(systemName: "chevron.right",
                          alignment: .trailing,
                          label: L10n.lookup(message.role == .user ? "下一版提问" : "下一版回答"),
                          disabled: index + 1 >= versions.count) {
                if versions.indices.contains(index + 1) { onSelect(message, versions[index + 1]) }
            }
        }
        .frame(minHeight: 28)
        .accessibilityElement(children: .contain)
    }

    private func versionButton(
        systemName: String,
        alignment: Alignment,
        label: String,
        disabled: Bool,
        action: @escaping () -> Void
    ) -> some View {
        let pointSize = 13 * model.preferences.messageActionScale
        return Button {
            guard DrawerInlineActionTapGate.allowsAction,
                  actionAdmission.allowsAction() else { return }
            model.performCardHaptic()
            action()
        } label: {
            Image(systemName: systemName)
                .font(.system(size: pointSize, weight: .semibold))
                .foregroundStyle(foregroundColor)
                .alignmentGuide(alignment == .leading ? .actionSymbolLeading : .leading) {
                    $0[.leading] + (alignment == .leading ? pointSize * 0.1 : 0)
                }
                .frame(width: 24, height: 28)
                .frame(width: 28, alignment: alignment)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .opacity(disabled ? 0.28 : 1)
        .accessibilityLabel(label)
    }

}

private struct MessageInlineActionsBar: View {
    @Environment(AppModel.self) private var model
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.messageInlineActionAdmission) private var actionAdmission
    let message: ChatMessage
    let onReaction: (ChatMessage, CGPoint) -> Void
    let onMenuAction: (ChatMessage, MessageMenuAction) -> Void
    let onEdit: (ChatMessage) -> Void
    let onRegenerate: (ChatMessage) -> Void
    let onSelectVersion: (ChatMessage, ChatMessage) -> Void
    @State private var isSpeaking = false

    private var textForActions: String {
        message.textForReading.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var isBookmarked: Bool {
        model.messages.first(where: { $0.id == message.id })?.reactions.bookmarkedAt != nil
    }

    private var foregroundColor: Color {
        colorScheme == .dark ? .white.opacity(0.78) : .black.opacity(0.72)
    }

    private var visibleAssistantActions: [AssistantMessageInlineAction] {
        model.preferences.assistantMessageActionOrder.filter {
            !model.preferences.hiddenAssistantMessageActions.contains($0)
        }
    }

    private var responseVersions: [ChatMessage] {
        guard message.role == .assistant else { return [] }
        return model.versions(for: message.id, in: message.conversationID)
    }

    var body: some View {
        let responseVersions = self.responseVersions
        let selectedResponseVersionIndex = responseVersions.firstIndex(where: { $0.id == message.id })
        let scale = model.preferences.messageActionScale
        let enlarged = scale > 1
        // Compensate for the change in glyph width inside each fixed 28 pt tap target.
        let itemSpacing = 6 + 16 * (scale - 1)
        MessageFooterFlowLayout(alignTrailing: false, itemSpacing: itemSpacing, wraps: enlarged) {
            if message.role == .assistant {
                ForEach(visibleAssistantActions) { action in
                    assistantAction(action)
                }
            } else {
                actionButton(
                    systemName: "doc.on.doc",
                    label: L10n.lookup("复制"),
                    disabled: textForActions.isEmpty
                ) {
                    UIPasteboard.general.string = textForActions
                }

                actionButton(
                    systemName: "arrow.clockwise",
                    label: L10n.lookup("重新发送"),
                    disabled: model.isConversationStreaming(message.conversationID)
                ) {
                    onRegenerate(message)
                }

                actionButton(
                    systemName: "pencil",
                    label: L10n.lookup("编辑"),
                    disabled: model.isConversationStreaming(message.conversationID)
                ) {
                    onEdit(message)
                }

                moreMenu
            }

            if responseVersions.count > 1,
               let selectedResponseVersionIndex {
                MessageVersionSelector(message: message, versions: responseVersions,
                                       index: selectedResponseVersionIndex, onSelect: onSelectVersion)
            }
        }
        .frame(height: enlarged ? nil : 28)
        .accessibilityElement(children: .contain)
        .onAppear {
            isSpeaking = DeviceTTSService.isSpeaking(messageID: message.id)
        }
        .onReceive(NotificationCenter.default.publisher(for: .deviceTTSPlaybackDidChange)) { _ in
            isSpeaking = DeviceTTSService.isSpeaking(messageID: message.id)
        }
    }

    @ViewBuilder
    private func assistantAction(_ action: AssistantMessageInlineAction) -> some View {
        switch action {
        case .copy:
            actionButton(
                systemName: action.systemImage,
                label: L10n.lookup(action.title),
                disabled: textForActions.isEmpty
            ) {
                UIPasteboard.general.string = textForActions
            }
        case .regenerate:
            actionButton(
                systemName: action.systemImage,
                label: L10n.lookup(action.title),
                disabled: model.isConversationStreaming(message.conversationID)
            ) {
                onRegenerate(message)
            }
        case .reaction:
            // Keep the symbol as the sizing view. The overlay resolves the
            // picker anchor at activation without observing scroll positions.
            actionGlyph(action.systemImage, color: message.reactions.userReaction == nil ? nil : .accentColor)
                .accessibilityHidden(true)
                .overlay {
                    GeometryReader { proxy in
                        Button {
                            performInlineAction {
                                let frame = proxy.frame(in: .global)
                                onReaction(message, CGPoint(x: frame.midX, y: frame.minY))
                            }
                        } label: {
                            Color.clear.contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(L10n.lookup(action.title))
                    }
                }
        case .speech:
            actionButton(
                systemName: isSpeaking ? "stop.circle" : action.systemImage,
                label: L10n.lookup(isSpeaking ? "停止朗读" : action.title),
                color: isSpeaking ? Color.green : nil,
                disabled: textForActions.isEmpty
            ) {
                DeviceTTSService.toggle(text: textForActions, messageID: message.id)
            }
        case .branch:
            actionButton(
                systemName: action.systemImage,
                label: L10n.lookup(action.title),
                disabled: model.isConversationStreaming(message.conversationID)
            ) {
                model.branchConversation(at: message.id)
            }
        case .edit:
            actionButton(
                systemName: action.systemImage,
                label: L10n.lookup(action.title),
                disabled: message.isStreaming || model.isConversationStreaming(message.conversationID)
            ) {
                onEdit(message)
            }
        case .selectMessages:
            actionButton(
                systemName: action.systemImage,
                label: L10n.lookup(action.title),
                disabled: model.isConversationStreaming(message.conversationID)
            ) {
                onMenuAction(message, .action(.standard(.selectMessages)))
            }
        case .more:
            moreMenu
        }
    }

    private var moreMenu: some View {
        let pointSize = 16 * model.preferences.messageActionScale
        return NativeMessageMenuButton(
            items: { messageMenuItems(message, model: model) },
            allowsPresentation: {
                DrawerInlineActionTapGate.allowsAction && actionAdmission.allowsAction()
            },
            onSelect: { onMenuAction(message, $0) },
            pointSize: pointSize,
            tintColor: UIColor(isBookmarked ? Color.accentColor : foregroundColor),
            accessibilityLabel: L10n.lookup("更多")
        )
        .frame(width: 28, height: 28)
        .accessibilityIdentifier("messageActions.more")
    }

    private func actionButton(
        systemName: String,
        label: String,
        color: Color? = nil,
        disabled: Bool = false,
        action: @escaping () -> Void
    ) -> some View {
        Button {
            performInlineAction(action)
        } label: {
            actionGlyph(systemName, color: color)
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .opacity(disabled ? 0.35 : 1)
        .accessibilityLabel(label)
    }

    private func actionGlyph(_ name: String, color: Color?) -> some View {
        let pointSize = 16 * model.preferences.messageActionScale
        return Image(systemName: name)
            .font(.system(size: pointSize, weight: .medium))
            .foregroundStyle(color ?? foregroundColor)
            // SF Symbols include a small side bearing inside their intrinsic frame.
            .alignmentGuide(.actionSymbolLeading) { $0[.leading] + pointSize * 0.1 }
            .frame(width: 28, height: 28)
            .contentShape(Rectangle())
    }

    private func performInlineAction(_ action: () -> Void) {
        guard DrawerInlineActionTapGate.allowsAction, actionAdmission.allowsAction() else { return }
        model.performCardHaptic()
        action()
    }
}

/// Captured only when details are opened. The message's recorded identifiers
/// remain authoritative even after the conversation changes model or provider.
private struct MessageDetailsSnapshot {
    let createdAt: Date
    let providerID: String?
    let providerName: String?
    let modelID: String?
    let modelName: String?

    init(message: ChatMessage, providers: [ProviderConfiguration]) {
        func recordedValue(_ value: String?) -> String? {
            guard let value = value?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !value.isEmpty else { return nil }
            return value
        }

        createdAt = message.createdAt
        providerID = recordedValue(message.providerID)
        let recordedModelID = recordedValue(message.modelID)
        modelID = recordedModelID
        let recordedProviderUUID = providerID.flatMap(UUID.init(uuidString:))
        let provider = providers.first { $0.id == recordedProviderUUID }
        providerName = recordedValue(provider?.name)
        modelName = recordedValue(provider?.models.first { $0.id == recordedModelID }?.displayName)
    }
}

private struct MessageDetailsContent: View {
    @Environment(\.locale) private var locale
    let details: MessageDetailsSnapshot

    var body: some View {
        ScrollView {
            VStack(spacing: 0) {
                detailRow(
                    L10n.lookup("消息时间"),
                    systemImage: "clock",
                    value: details.createdAt.formatted(
                        .dateTime.year().month().day().hour().minute().second().locale(locale)
                    ),
                    identifier: "messageDetails.time"
                )
                rowDivider
                detailRow(
                    L10n.lookup("provider.field.label"),
                    systemImage: "network",
                    value: details.providerName ?? L10n.lookup(
                        details.providerID == nil ? "未记录" : "未找到原供应商"
                    ),
                    identifier: "messageDetails.provider"
                )
                rowDivider
                detailRow(
                    L10n.lookup("模型"),
                    systemImage: "cube",
                    value: details.modelName ?? details.modelID ?? L10n.lookup("未记录"),
                    secondary: details.modelName != nil && details.modelName != details.modelID
                        ? details.modelID : nil,
                    identifier: "messageDetails.model"
                )
            }
            .background(Color.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 18))
            .padding(.horizontal, 20)
            .padding(.top, 8)
            .padding(.bottom, 20)
        }
    }

    private var rowDivider: some View {
        Divider().padding(.leading, 52).padding(.trailing, 16)
    }

    private func detailRow(
        _ title: String,
        systemImage: String,
        value: String,
        secondary: String? = nil,
        identifier: String
    ) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: systemImage)
                .font(.system(size: 17, weight: .regular))
                .foregroundStyle(.secondary)
                .frame(width: 24, height: 24)
                .padding(.top, 8)
            VStack(alignment: .leading, spacing: 5) {
                Text(title)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                Text(verbatim: value)
                    .font(.body)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier(identifier)
                if let secondary {
                    Text(verbatim: secondary)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier(identifier + ".id")
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(16)
    }
}

private enum MessageMenuAction: Identifiable {
    case details
    case action(AssistantMessageMoreActionItem)

    var id: String {
        switch self {
        case .details: "message-details"
        case .action(let action): action.id
        }
    }
}

private struct MessageMenuItem: Identifiable {
    let action: MessageMenuAction
    let title: String
    let systemImage: String
    var isDestructive = false
    var isDisabled = false

    var id: String { action.id }
}

@MainActor
private func messageMenuVersionCount(_ message: ChatMessage, model: AppModel) -> Int {
    guard message.role == .assistant || message.isUserEditVersion == true else { return 1 }
    return max(model.versions(for: message.id, in: message.conversationID).count, 1)
}

/// Both native menu entrances use the same labels, ordering and availability.
/// UIKit resolves this at presentation time; SwiftUI resolves it for the submenu.
@MainActor
private func messageMenuItems(_ message: ChatMessage, model: AppModel) -> [MessageMenuItem] {
    let message = model.messages.first(where: { $0.id == message.id }) ?? message
    let isBookmarked = message.reactions.bookmarkedAt != nil
    let versionCount = messageMenuVersionCount(message, model: model)
    let isStreaming = model.isConversationStreaming(message.conversationID)
    let isUserVersionDeletionDisabled = message.isUserEditVersion == true && isStreaming
    let actions: [AssistantMessageMoreActionItem]
    if message.role == .assistant {
        actions = model.preferences.assistantMessageMoreActionItems.filter { item in
            switch item {
            case .standard(let action):
                !model.preferences.hiddenAssistantMessageMoreActions.contains(action)
            case .deleteAllVersions:
                model.preferences.showDeleteAllMessageVersionsAction && versionCount > 1
            }
        }
    } else {
        var items: [AssistantMessageMoreActionItem] = []
        if model.preferences.aiMessageReactionsEnabled || isBookmarked {
            items.append(.standard(.bookmark))
        }
        items.append(contentsOf: [.standard(.copy), .standard(.share)])
        if message.role == .user {
            items.append(contentsOf: [.standard(.branch), .standard(.regenerate), .standard(.selectMessages)])
        } else {
            items.append(.standard(.edit))
        }
        items.append(.standard(.delete))
        if message.role == .user && versionCount > 1 { items.append(.deleteAllVersions) }
        actions = items
    }

    var rows = actions.map { item -> MessageMenuItem in
        var row = MessageMenuItem(action: .action(item), title: L10n.lookup(item.title), systemImage: item.systemImage)
        switch item {
        case .deleteAllVersions:
            row.isDestructive = true
            row.isDisabled = isUserVersionDeletionDisabled
        case .standard(let action):
            switch action {
            case .bookmark:
                row = MessageMenuItem(
                    action: .action(item),
                    title: L10n.lookup(isBookmarked ? "取消收藏" : action.title),
                    systemImage: isBookmarked ? "bookmark.slash" : action.systemImage
                )
            case .copy, .share:
                row.isDisabled = message.text.isEmpty
            case .selectMessages:
                row.isDisabled = isStreaming
            case .branch, .regenerate:
                row.isDisabled = isStreaming
                if action == .regenerate && message.role != .assistant {
                    row = MessageMenuItem(action: .action(item), title: L10n.lookup("重新发送"),
                                          systemImage: action.systemImage, isDisabled: isStreaming)
                }
            case .edit:
                row.isDisabled = message.isStreaming || isStreaming
            case .delete:
                row = MessageMenuItem(
                    action: .action(item),
                    title: L10n.lookup(versionCount > 1 ? "删除当前版本" : "删除"),
                    systemImage: action.systemImage,
                    isDestructive: true,
                    isDisabled: isUserVersionDeletionDisabled
                )
            }
        }
        return row
    }
    // Keep the user's saved action order. Details remain accessible even if
    // every configurable action is hidden, immediately before deletion.
    let insertionIndex = actions.firstIndex(of: .standard(.delete))
        ?? actions.firstIndex(of: .deleteAllVersions) ?? actions.count
    rows.insert(MessageMenuItem(action: .details, title: L10n.lookup("消息详情"), systemImage: "info.circle"),
                at: insertionIndex)
    return rows
}

/// Explicit template colours keep SwiftUI context-menu symbols and UIKit
/// button-menu symbols consistent, including the destructive icon in iOS 27.
@MainActor
private func messageMenuSymbol(
    _ name: String, isDestructive: Bool = false, colorScheme: ColorScheme
) -> UIImage {
    let traits = UITraitCollection(userInterfaceStyle: colorScheme == .dark ? .dark : .light)
    let color = (isDestructive ? UIColor.systemRed : UIColor.label).resolvedColor(with: traits)
    return UIImage(systemName: name)?.withTintColor(color, renderingMode: .alwaysOriginal) ?? UIImage()
}

private struct MessageActionsMenuItems: View {
    @Environment(AppModel.self) private var model
    @Environment(\.colorScheme) private var colorScheme
    let message: ChatMessage
    let onSelect: (MessageMenuAction) -> Void

    var body: some View {
        ForEach(messageMenuItems(message, model: model)) { item in
            Button(role: item.isDestructive ? .destructive : nil) {
                onSelect(item.action)
            } label: {
                Label {
                    Text(item.title)
                } icon: {
                    Image(uiImage: messageMenuSymbol(item.systemImage,
                        isDestructive: item.isDestructive, colorScheme: colorScheme))
                }
            }
            .disabled(item.isDisabled)
        }
    }
}

/// UIButton supplies the system menu, anchoring and animation. Its public
/// context-menu delegate lets us apply the same runtime keyboard/drawer gate
/// as the neighbouring buttons without observing keyboard state in every row.
@MainActor
private final class NativeMessageMenuAnchor {
    weak var button: UIButton?

    func present() {
        // Keep this handoff outside SwiftUI state: rebuilding a visible context
        // menu while its action dismisses can restore the original menu.
        DispatchQueue.main.async { [weak self, weak button] in
            guard let button, self?.button === button, button.window != nil else { return }
            if #available(iOS 17.4, *) { button.performPrimaryAction() }
        }
    }
}

private struct NativeMessageMenuButton: View {
    @Environment(\.colorScheme) private var colorScheme
    let items: () -> [MessageMenuItem]
    let allowsPresentation: () -> Bool
    let onSelect: (MessageMenuAction) -> Void
    let pointSize: CGFloat
    let tintColor: UIColor
    let accessibilityLabel: String
    var showsGlyph = true
    var presentationAnchor: NativeMessageMenuAnchor?
    var onDismiss: (() -> Void)? = nil

    var body: some View {
        NativeSymbolMenuButton(symbol: showsGlyph ? "ellipsis" : nil, pointSize: pointSize,
                               tintColor: tintColor, accessibilityLabel: accessibilityLabel,
                               allowsPresentation: allowsPresentation, presentationAnchor: presentationAnchor,
                               onDismiss: onDismiss) {
            UIMenu(children: items().map { item in
                var attributes: UIMenuElement.Attributes = []
                if item.isDestructive { attributes.insert(.destructive) }
                if item.isDisabled { attributes.insert(.disabled) }
                return UIAction(title: item.title,
                                image: messageMenuSymbol(item.systemImage,
                                    isDestructive: item.isDestructive, colorScheme: colorScheme),
                                identifier: UIAction.Identifier(item.id), attributes: attributes) { _ in
                    onSelect(item.action)
                }
            })
        }
    }
}

/// Shared system menu. Controls with a separate tap action present on long press.
private struct NativeSymbolMenuButton: UIViewRepresentable {
    @Environment(\.isEnabled) private var isEnabled
    let symbol: String?
    let pointSize: CGFloat
    let tintColor: UIColor
    let accessibilityLabel: String
    var allowsPresentation: () -> Bool = { true }
    var presentationAnchor: NativeMessageMenuAnchor?
    var onDismiss: (() -> Void)?
    var primaryAction: (() -> Void)? = nil
    var onPresent: (() -> Void)? = nil
    let makeMenu: () -> UIMenu

    func makeUIView(context: Context) -> MenuButton {
        let button = MenuButton(type: .system)
        if primaryAction != nil {
            button.addAction(UIAction { [weak button] _ in button?.onTap?() }, for: .primaryActionTriggered)
        }
        button.showsMenuAsPrimaryAction = primaryAction == nil
        button.preferredMenuElementOrder = .fixed
        button.backgroundColor = .clear
        return button
    }

    func updateUIView(_ button: MenuButton, context: Context) {
        button.tintColor = tintColor
        button.isEnabled = isEnabled
        let image = symbol.flatMap { UIImage(systemName: $0, withConfiguration:
            UIImage.SymbolConfiguration(pointSize: pointSize, weight: .medium)) }
        button.setImage(image, for: .normal)
        button.accessibilityLabel = accessibilityLabel
        button.isAccessibilityElement = symbol != nil || primaryAction != nil
        button.accessibilityElementsHidden = !button.isAccessibilityElement
        button.onTap = primaryAction
        button.onPresent = onPresent
        button.allowsPresentation = allowsPresentation
        button.onDismiss = onDismiss
        button.makeMenu = makeMenu
        if button.menu == nil { button.menu = makeMenu() }
        presentationAnchor?.button = button
    }

    final class MenuButton: UIButton {
        var allowsPresentation: () -> Bool = { true }
        var onTap: (() -> Void)?
        var onPresent: (() -> Void)?
        var makeMenu: (() -> UIMenu)?
        var onDismiss: (() -> Void)?

        override func contextMenuInteraction(_ interaction: UIContextMenuInteraction,
                                             willDisplayMenuFor configuration: UIContextMenuConfiguration,
                                             animator: (any UIContextMenuInteractionAnimating)?) {
            super.contextMenuInteraction(interaction, willDisplayMenuFor: configuration, animator: animator)
            onPresent?()
        }

        override func contextMenuInteraction(
            _ interaction: UIContextMenuInteraction,
            configurationForMenuAtLocation location: CGPoint
        ) -> UIContextMenuConfiguration? {
            guard allowsPresentation() else { return nil }
            menu = makeMenu?()
            return super.contextMenuInteraction(interaction, configurationForMenuAtLocation: location)
        }

        override func contextMenuInteraction(_ interaction: UIContextMenuInteraction,
                                             willEndFor configuration: UIContextMenuConfiguration,
                                             animator: (any UIContextMenuInteractionAnimating)?) {
            super.contextMenuInteraction(interaction, willEndFor: configuration, animator: animator)
            guard let onDismiss else { return }
            if let animator { animator.addCompletion { onDismiss() } }
            else { DispatchQueue.main.async { onDismiss() } }
        }
    }
}

@MainActor
private struct MessageDeletionConfirmation {
    let message: ChatMessage
    let deletesAllVersions: Bool
    let versionCount: Int

    var title: String {
        L10n.lookup(deletesAllVersions ? "完全删除所有版本" : "删除消息")
    }

    var actionTitle: String {
        L10n.lookup(deletesAllVersions ? "完全删除" : (versionCount > 1 ? "删除当前版本" : "删除"))
    }

    var explanation: String {
        if deletesAllVersions {
            return L10n.format(
                message.role == .user
                    ? "将永久删除这条提问的全部 %@ 个版本。回答和后续消息会保留。此操作无法撤销。"
                    : "将永久删除这条回答的全部 %@ 个版本。前面的用户消息与其他消息会保留，此操作无法撤销。",
                [String(versionCount)]
            )
        }
        guard versionCount > 1 else { return L10n.lookup("删除这条消息？") }
        return L10n.lookup(message.role == .user
            ? "只删除这个提问版本？回答和后续对话会保留。"
            : "只删除当前显示的这个回复版本，其他版本会保留。")
    }
}

private struct MessageDetailsSheet: View {
    @Environment(\.dismiss) private var dismiss
    let details: MessageDetailsSnapshot

    var body: some View {
        NavigationStack {
            MessageDetailsContent(details: details)
                .navigationTitle(L10n.lookup("消息详情"))
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button(L10n.lookup("完成")) { dismiss() }
                    }
                }
        }
        .presentationDetents([.height(380), .large])
        .presentationDragIndicator(.visible)
    }
}

@MainActor
private enum HistoricalGroupReplySegmenter {
    private final class Entry: NSObject {
        let text: String
        let maximumSegments: Int
        let segments: [String]
        init(text: String, maximumSegments: Int, segments: [String]) {
            self.text = text
            self.maximumSegments = maximumSegments
            self.segments = segments
        }
    }

    // Old group messages have no persisted boundaries. Reuse their natural-
    // paragraph presentation without rewriting history or evaluating old regexes.
    private static let results: NSCache<NSUUID, Entry> = {
        let cache = NSCache<NSUUID, Entry>()
        cache.countLimit = 128
        cache.totalCostLimit = 2 * 1024 * 1024
        return cache
    }()

    static func segments(messageID: UUID, in text: String, maximumSegments: Int) -> [String] {
        let key = messageID as NSUUID
        if let entry = results.object(forKey: key),
           entry.text.utf8.elementsEqual(text.utf8),
           entry.maximumSegments == maximumSegments {
            return entry.segments
        }
        var scanner = ReplySegmentScanner(maximumSegments: maximumSegments)
        scanner.advance(through: text)
        let segments = scanner.segmentation.segments(in: text)
        let cost = text.utf8.count + segments.reduce(0) { $0 + $1.utf8.count }
        if cost <= 512 * 1024 {
            results.setObject(Entry(text: text, maximumSegments: maximumSegments, segments: segments),
                              forKey: key, cost: cost)
        } else {
            results.removeObject(forKey: key)
        }
        return segments
    }
}

private struct ChatBackgroundView: View {
    @Environment(AppModel.self) private var model
    let profile: AssistantProfile

    var body: some View {
        let strength = model.preferences.chatBackgroundMaskStrength
        let topOpacity = min(max(0.20 * strength, 0.0), 1.0)
        let bottomOpacity = min(max(0.50 * strength, 0.0), 1.0)
        GeometryReader { proxy in
            let viewportSize = proxy.size
            ZStack {
                Color(uiColor: model.themeSurfaceUIColor)
                if let image = AssistantMediaStore.image(for: profile.background) {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFill()
                        .frame(width: viewportSize.width, height: viewportSize.height)
                        .clipped()
                        .overlay(Color.black.opacity(0.04))
                    LinearGradient(
                        colors: [
                            Color(uiColor: model.themeSurfaceUIColor).opacity(topOpacity),
                            Color(uiColor: model.themeSurfaceUIColor).opacity(bottomOpacity)
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                    .frame(width: viewportSize.width, height: viewportSize.height)
                }
            }
            .frame(width: viewportSize.width, height: viewportSize.height)
        }
        .ignoresSafeArea()
    }
}

@MainActor enum TokenUsageFormatter {
    static func summary(_ usage: TokenUsage) -> String? {
        var parts: [String] = []
        if let prompt = usage.promptTokens { parts.append("↑\(prompt)") }
        if let completion = usage.completionTokens { parts.append("↓\(completion)") }
        let total = usage.totalTokens ?? {
            guard usage.promptTokens != nil || usage.completionTokens != nil else { return nil }
            return (usage.promptTokens ?? 0) + (usage.completionTokens ?? 0)
        }()
        guard !parts.isEmpty || total != nil else { return nil }
        if let total { parts.append(L10n.format("共 %@ tokens", [String(describing: total)])) }
        return parts.joined(separator: " · ")
    }
}

private struct ChatBubbleSurface: View {
    @Environment(\.colorScheme) private var colorScheme

    let style: ChatBubbleStyle
    let baseColor: Color
    let opacity: Double
    let liquidGlassOpacity: Double
    let appleGlassOpacity: Double
    let cornerRadius: CGFloat

    private var shape: RoundedRectangle {
        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
    }

    private var effectiveOpacity: Double {
        opacity == 0 ? 0 : max(opacity, 0.04)
    }

    @ViewBuilder
    var body: some View {
        switch style {
        case .plain:
            Color.clear
        case .defaultStyle:
            shape
                .fill(baseColor.opacity(max(effectiveOpacity, 0.08)))
        case .liquidGlass:
            crystalGlassSurface
        case .appleGlass:
            systemLiquidGlassSurface
        case .frosted:
            ZStack {
                shape.fill(.thinMaterial)
                shape.fill(baseColor.opacity(effectiveOpacity))
            }
        case .solid:
            shape
                .fill(baseColor.opacity(max(effectiveOpacity, 0.72)))
        case .aurora:
            shape
                .fill(
                    LinearGradient(
                        colors: [
                            baseColor.opacity(max(effectiveOpacity, 0.18)),
                            Color.accentColor.opacity(max(effectiveOpacity * 0.75, 0.10)),
                            Color.purple.opacity(max(effectiveOpacity * 0.55, 0.08))
                        ],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                )
        case .outline:
            ZStack {
                shape.fill(baseColor.opacity(effectiveOpacity * 0.35))
                shape.stroke(baseColor.opacity(max(effectiveOpacity, 0.45)), lineWidth: 1.1)
            }
        case .glossy:
            ZStack {
                shape
                    .fill(baseColor.opacity(max(effectiveOpacity, 0.16)))
                    .overlay(alignment: .top) {
                        LinearGradient(
                            colors: [.white.opacity(0.35), .white.opacity(0.03)],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                        .clipShape(shape)
                    }
                shape.stroke(.white.opacity(0.16), lineWidth: 0.7)
            }
        }
    }

    /// The hand-built glass from old Kelivo. On iOS the material already gives
    /// the silhouette enough separation, so keep the edge softly tinted
    /// instead of stacking a bright white rim and halo on top of it.
    private var crystalGlassSurface: some View {
        let clarity = min(max(liquidGlassOpacity, 0), 1)
        let isDark = colorScheme == .dark
        let surfaceAlpha = interpolate(
            from: isDark ? 0.075 : 0.105,
            to: isDark ? 0.014 : 0.010,
            by: clarity
        )
        let tintAlpha = effectiveOpacity * interpolate(
            from: isDark ? 0.18 : 0.16,
            to: 0.035,
            by: clarity
        )
        let topHighlightAlpha = interpolate(
            from: isDark ? 0.09 : 0.18,
            to: isDark ? 0.05 : 0.10,
            by: clarity
        )
        let lowerShadowAlpha = interpolate(
            from: isDark ? 0.10 : 0.035,
            to: isDark ? 0.035 : 0.010,
            by: clarity
        )
        let lowerShadowRadius = interpolate(from: 12, to: 8, by: clarity)

        return ZStack {
            shape.fill(.ultraThinMaterial)
            shape.fill(Color.white.opacity(surfaceAlpha))
            shape.fill(baseColor.opacity(tintAlpha))
            shape.fill(
                LinearGradient(
                    gradient: Gradient(stops: [
                        .init(color: .white.opacity(topHighlightAlpha), location: 0),
                        .init(
                            color: .white.opacity(interpolate(
                                from: isDark ? 0.018 : 0.036,
                                to: isDark ? 0.004 : 0.010,
                                by: clarity
                            )),
                            location: 0.34
                        ),
                        .init(
                            color: .white.opacity(interpolate(
                                from: isDark ? 0.010 : 0.024,
                                to: isDark ? 0.002 : 0.006,
                                by: clarity
                            )),
                            location: 0.72
                        ),
                        .init(color: .white.opacity(isDark ? 0.002 : 0.004), location: 1)
                    ]),
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
            )
            shape.fill(
                EllipticalGradient(
                    gradient: Gradient(stops: [
                        .init(
                            color: .white.opacity(interpolate(
                                from: isDark ? 0.12 : 0.22,
                                to: isDark ? 0.05 : 0.085,
                                by: clarity
                            )),
                            location: 0
                        ),
                        .init(
                            color: .white.opacity(interpolate(
                                from: isDark ? 0.020 : 0.040,
                                to: isDark ? 0.004 : 0.010,
                                by: clarity
                            )),
                            location: 0.38
                        ),
                        .init(color: .clear, location: 1)
                    ]),
                    center: UnitPoint(x: 0.06, y: 0.04),
                    startRadiusFraction: 0,
                    endRadiusFraction: 1.15
                )
            )
            shape.fill(
                LinearGradient(
                    gradient: Gradient(stops: [
                        .init(
                            color: .white.opacity(interpolate(
                                from: isDark ? 0.035 : 0.075,
                                to: isDark ? 0.010 : 0.020,
                                by: clarity
                            )),
                            location: 0
                        ),
                        .init(color: .clear, location: 0.50),
                        .init(color: .white.opacity(isDark ? 0.002 : 0), location: 1)
                    ]),
                    startPoint: .top,
                    endPoint: .bottom
                )
            )
        }
        .clipShape(shape)
        .overlay {
            shape
                .strokeBorder(
                    baseColor.opacity(isDark ? 0.08 : 0.055),
                    lineWidth: 0.5
                )
        }
        .shadow(
            color: Color.black.opacity(lowerShadowAlpha),
            radius: lowerShadowRadius,
            x: 0,
            y: 4
        )
    }

    @ViewBuilder
    private var systemLiquidGlassSurface: some View {
        if #available(iOS 26.0, *) {
            let requestedTint = min(max(max(appleGlassOpacity, effectiveOpacity), 0), 1)
            let tintColor: Color? = requestedTint == 0
                ? nil
                : baseColor.opacity(requestedTint * 0.45)
            shape
                .fill(baseColor.opacity(effectiveOpacity * 0.08))
                .glassEffect(
                    .regular.tint(tintColor),
                    in: shape
                )
                // Streaming changes the bubble's bounds frequently. Keep the
                // same surface instead of asking glass to morph between sizes.
                .glassEffectTransition(.identity)
        } else {
            ZStack {
                shape.fill(.regularMaterial)
                shape.fill(baseColor.opacity(max(appleGlassOpacity, effectiveOpacity)))
                shape.stroke(.white.opacity(0.18), lineWidth: 0.7)
            }
        }
    }

    private func interpolate(from start: Double, to end: Double, by amount: Double) -> Double {
        start + ((end - start) * amount)
    }
}

struct ContextBoundaryDivider: View {
    let compressed: Bool
    let showSummary: () -> Void

    private var rule: some View {
        Rectangle().fill(Color.secondary.opacity(0.25)).frame(height: 0.7)
    }

    var body: some View {
        HStack(spacing: 10) {
            rule
            if compressed {
                Button(action: showSummary) {
                    HStack(spacing: 5) {
                        Text(L10n.lookup("上下文已压缩"))
                        Image(systemName: "exclamationmark.circle")
                            .font(.system(size: 14))
                    }
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .fixedSize(horizontal: true, vertical: false)
                .accessibilityLabel(L10n.lookup("上下文已压缩，查看摘要"))
                .accessibilityIdentifier("context.compression.summary")
            } else {
                Text(L10n.lookup("上下文已清除")).fixedSize()
            }
            rule
        }
        .font(.system(size: 12))
        .foregroundStyle(.secondary)
        .padding(.vertical, 2)
    }
}

private struct MessageInterruptionDetails: View {
    @Environment(\.nativeChatRowDisclosureMotion) private var nativeDisclosureMotion
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isExpanded = false
    let reason: String?

    private var displayedReason: String {
        guard let reason, !reason.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return L10n.lookup("这条回复没有保存具体的中断原因。")
        }
        return reason
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button {
                guard DrawerInlineActionTapGate.allowsAction else { return }
                if reduceMotion {
                    nativeDisclosureMotion?.beginManualMeasuredDisclosure()
                    isExpanded.toggle()
                } else {
                    ChatDisclosureMotion.animate(using: nativeDisclosureMotion) {
                        isExpanded.toggle()
                    }
                }
            } label: {
                Text(L10n.lookup("回复已中断"))
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityValue(L10n.lookup(isExpanded ? "已展开" : "已收起"))
            .accessibilityHint(L10n.lookup(isExpanded ? "轻点收起中断原因" : "轻点展开中断原因"))
            .accessibilityIdentifier("message-interruption-toggle")

            if isExpanded {
                Text(verbatim: displayedReason)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(10)
                    .background(.secondary.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
                    .accessibilityIdentifier("message-interruption-reason")
                    .transition(ChatDisclosureMotion.transition)
            }
        }
    }
}

private enum ChatDisclosureMotion {
    static let animation = Animation.timingCurve(0.16, 1, 0.3, 1, duration: 0.18)
    static var transition: AnyTransition { .opacity }

    @MainActor
    static func animate(
        using nativeMotion: NativeChatRowDisclosureMotion?,
        completion: (() -> Void)? = nil,
        changes: () -> Void
    ) {
        if let nativeMotion {
            nativeMotion.animate(animation, completion: completion, changes: changes)
        } else if let completion {
            withAnimation(animation, completionCriteria: .removed, changes, completion: completion)
        } else {
            withAnimation(animation, changes)
        }
    }
}

/// Measure the complete selectable content, but reveal its height from the top.
/// The answer below and the detail's clip use this same animated height.
private struct ReasoningRevealLayout: Layout {
    var progress: CGFloat
    var animatableData: CGFloat {
        get { progress }
        set { progress = newValue }
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let content = subviews.first else { return CGSize(width: proposal.width ?? 0, height: 0) }
        let size = content.sizeThatFits(ProposedViewSize(width: proposal.width, height: nil))
        return CGSize(width: proposal.width ?? size.width, height: size.height * min(1, max(0, progress)))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: bounds.origin, anchor: .topLeading,
                             proposal: ProposedViewSize(width: bounds.width, height: nil))
    }
}

private struct ReasoningDetails<Content: View>: View {
    @State private var mounted: Bool
    @State private var progress: CGFloat
    @State private var transitionID = UUID()
    let isExpanded: Bool
    let content: Content

    init(isExpanded: Bool, @ViewBuilder content: () -> Content) {
        self.isExpanded = isExpanded
        self.content = content()
        _mounted = State(initialValue: isExpanded)
        _progress = State(initialValue: isExpanded ? 1 : 0)
    }

    var body: some View {
        ReasoningRevealLayout(progress: progress) {
            if mounted { content.transition(.identity) }
        }
        .clipped()
        .allowsHitTesting(isExpanded)
        .accessibilityHidden(!isExpanded)
        // While the detail shrinks, the first answer and the card share one
        // measured row. A pinned viewport should follow that height directly.
        .preference(key: NativeChatStableStreamingBottomKey.self, value: mounted && !isExpanded ? .reasoningCollapse : nil)
        .onChange(of: isExpanded) { _, expanded in
            let request = UUID()
            transitionID = request
            let changes = {
                if expanded { mounted = true }
                progress = expanded ? 1 : 0
            }
            let completion = {
                guard transitionID == request, !isExpanded else { return }
                var transaction = Transaction()
                transaction.disablesAnimations = true
                withTransaction(transaction) { mounted = false }
            }
            let animation = Animation.timingCurve(0.2, 0.8, 0.2, 1, duration: 0.3)
            // This also runs for automatic stream transitions. Reading
            // ownership belongs to the card's button, not a layout change.
            withAnimation(animation, completionCriteria: .removed, changes, completion: completion)
        }
        .onDisappear {
            transitionID = UUID()
            var transaction = Transaction()
            transaction.disablesAnimations = true
            withTransaction(transaction) {
                mounted = isExpanded
                progress = isExpanded ? 1 : 0
            }
        }
    }
}

private struct ReasoningCard: View {
    @Environment(AppModel.self) private var model
    @Environment(\.nativeChatRowDisclosureMotion) private var nativeMotion
    @State private var isLocallyCollapsed: Bool
    @State private var lastManualOpen: TimeInterval = 0
    let message: ChatMessage
    let segment: ReasoningSegment
    var allowsTextSelection = true
    let onStreamingCollapseChanged: (UUID, UUID, Bool) -> Void

    init(
        message: ChatMessage,
        segment: ReasoningSegment,
        allowsTextSelection: Bool = true,
        startsCollapsed: Bool,
        onStreamingCollapseChanged: @escaping (UUID, UUID, Bool) -> Void
    ) {
        self.message = message
        self.segment = segment
        self.allowsTextSelection = allowsTextSelection
        self.onStreamingCollapseChanged = onStreamingCollapseChanged
        _isLocallyCollapsed = State(initialValue: startsCollapsed)
    }

    private var isThinking: Bool {
        segment.finishedAt == nil && message.isStreaming
    }

    private var isExpanded: Bool {
        if model.preferences.fullyCollapseThinking || isThinking {
            return !isLocallyCollapsed
        }
        return (!model.preferences.autoCollapseThinking && segment.finishedAt != nil) || segment.expanded
    }

    private var durationText: String? {
        guard let start = segment.startedAt, let end = segment.finishedAt else { return nil }
        let seconds = max(1, Int(end.timeIntervalSince(start).rounded()))
        return L10n.format("%@ 秒", [String(describing: seconds)])
    }

    private var visibleArrival: ReasoningTextArrival? {
        guard isThinking, isExpanded, let arrival = model.reasoningArrivals[message.id],
              arrival.segmentID == segment.id, arrival.receivedAt > lastManualOpen else { return nil }
        return arrival
    }

    private var plainDurationText: String? {
        guard let start = segment.startedAt, let end = segment.finishedAt else { return nil }
        let seconds = max(1, Int(end.timeIntervalSince(start).rounded()))
        return "\(seconds)s"
    }

    private var usesPlainStyle: Bool {
        model.preferences.thinkingChatBubbleStyle == .plain
    }

    private var activeThinkingTitle: String {
        let configuredTitle = model.preferences.thinkingBubbleTitle
        return configuredTitle.isEmpty ? L10n.lookup("思考中…") : configuredTitle
    }

    private var plainHeaderTitle: String {
        guard !isThinking else { return activeThinkingTitle }
        let baseTitle = L10n.lookup("思考了")
        guard let plainDurationText else { return baseTitle }
        return "\(baseTitle) \(plainDurationText)"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                let allowsAction = DrawerInlineActionTapGate.allowsAction
                guard allowsAction else { return }
                nativeMotion?.beginManualMeasuredDisclosure()
                if model.preferences.fullyCollapseThinking || isThinking {
                    let nextCollapsed = !isLocallyCollapsed
                    if !nextCollapsed { lastManualOpen = CACurrentMediaTime() }
                    isLocallyCollapsed = nextCollapsed
                    if isThinking {
                        onStreamingCollapseChanged(
                            message.id,
                            segment.id,
                            nextCollapsed
                        )
                    }
                } else {
                    model.toggleReasoningExpanded(messageID: message.id, segmentID: segment.id)
                }
            } label: {
                if usesPlainStyle {
                    HStack(spacing: 5) {
                        Text(plainHeaderTitle)
                            .font(.system(size: 15, weight: .regular))
                            .foregroundStyle(.secondary)
                        if isThinking {
                            ProgressView()
                                .controlSize(.mini)
                                .tint(Color(uiColor: .secondaryLabel))
                        }
                        Image(systemName: "chevron.down")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .rotationEffect(.degrees(isExpanded ? 180 : 0))
                        Spacer(minLength: 0)
                    }
                    .contentShape(Rectangle())
                } else {
                    HStack(spacing: 7) {
                        Image(systemName: "brain.head.profile")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(Color.accentColor)
                        Text(isThinking ? activeThinkingTitle : L10n.lookup("思考过程"))
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(.primary)
                        if isThinking {
                            ProgressView()
                                .controlSize(.mini)
                                .tint(Color(uiColor: .secondaryLabel))
                        } else if let durationText {
                            Text(durationText)
                                .font(.system(size: 12))
                                .foregroundStyle(.tertiary)
                        }
                        Spacer(minLength: 0)
                        Image(systemName: "chevron.down")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .rotationEffect(.degrees(isExpanded ? 180 : 0))
                    }
                    .contentShape(Rectangle())
                }
            }
            .buttonStyle(.plain)
            .animation(ChatDisclosureMotion.animation, value: isExpanded)

            ReasoningDetails(isExpanded: isExpanded && !segment.text.isEmpty) {
                MessageMarkdownView(
                    text: segment.text,
                    fontSize: 14,
                    lineSpacing: 3,
                    isStreaming: isThinking,
                    isReasoningText: true,
                    reasoningArrival: visibleArrival,
                    rendersMarkdown: model.preferences.enableReasoningMarkdown,
                    htmlRunnerEnabled: model.preferences.htmlRunnerEnabled,
                    htmlRunnerAllowCurrentChat: model.preferences.htmlRunnerAllowCurrentChat,
                    htmlRunnerConversationID: message.conversationID,
                    autoCollapseCodeBlock: model.preferences.autoCollapseCodeBlock,
                    collapsedCodeLineLimit: model.preferences.autoCollapseCodeBlockLines,
                    codeBlockAppearance: model.preferences.codeBlockAppearance,
                    allowsTextSelection: allowsTextSelection,
                    prefersUnifiedNativeSelection: true,
                    preparesDisclosureContent: true,
                    foregroundColor: thinkingTextColor ?? (usesPlainStyle ? Color.primary : Color.secondary),
                    selectionTintColor: Color(uiColor: model.themeTextSelectionUIColor),
                    fontName: model.preferences.appFontPostScriptName
                )
                .foregroundStyle(thinkingTextColor ?? (usesPlainStyle ? Color.primary : Color.secondary))
                .padding(.top, usesPlainStyle ? 12 : 9)
            }
        }
        .padding(
            usesPlainStyle
                ? EdgeInsets(top: 2, leading: 0, bottom: 2, trailing: 0)
                : EdgeInsets(top: 12, leading: 12, bottom: 12, trailing: 12)
        )
        .frame(maxWidth: .infinity, alignment: .leading)
        .background {
            if !usesPlainStyle {
                ChatBubbleSurface(
                    style: model.preferences.thinkingChatBubbleStyle,
                    baseColor: thinkingBubbleColor,
                    opacity: model.preferences.thinkingChatBubbleOpacity,
                    liquidGlassOpacity: model.preferences.liquidGlassBubbleOpacity,
                    appleGlassOpacity: model.preferences.appleGlassBubbleOpacity,
                    cornerRadius: 14
                )
            }
        }
    }

    private var thinkingBubbleColor: Color {
        Color(argb: model.preferences.thinkingChatBubbleColorARGB)
            ?? Color.primary.opacity(0.04)
    }

    private var thinkingTextColor: Color? {
        Color(argb: model.preferences.thinkingChatTextColorARGB)
    }
}

private func isWebSearchToolEvent(_ event: ToolEvent) -> Bool {
    let normalizedName = event.name
        .trimmingCharacters(in: .whitespacesAndNewlines)
        .lowercased()
    return normalizedName == "search_web"
        || normalizedName == "web_search"
        || normalizedName == "web_search_preview"
        || normalizedName == "builtin_search"
        || normalizedName.hasPrefix("web_search_")
}

private struct ToolEventParsedResult {
    let object: [String: Any]?
    let previewRaw: String?
    let previewValue: Any?

    init(event: ToolEvent) {
        guard let raw = event.resultText else {
            object = nil
            previewRaw = nil
            previewValue = nil
            return
        }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let value = Self.parse(raw)
        object = value as? [String: Any]
        previewRaw = trimmed.isEmpty ? nil : trimmed
        // Previews historically trim broader whitespace than JSON accepts.
        // Retry only that failure case; error detection still uses the raw object.
        previewValue = value ?? (trimmed != raw && !trimmed.isEmpty ? Self.parse(trimmed) : nil)
    }

    private static func parse(_ raw: String) -> Any? {
        guard let data = raw.data(using: .utf8) else { return nil }
        return try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
    }

    func hasError(for event: ToolEvent) -> Bool {
        event.status == .failed || object?["error"] != nil
    }
}

private struct ToolEventResultPresentation: Identifiable {
    let event: ToolEvent
    let result: ToolEventParsedResult

    var id: UUID { event.id }

    init(event: ToolEvent) {
        self.event = event
        result = ToolEventParsedResult(event: event)
    }
}

@MainActor private enum ToolEventDetailFormatter {
    // Use the arguments and receipt from this call: the live memory may have changed since.
    static func memoryChange(name: String, requestedContent: String?, result: ToolEventParsedResult) -> String {
        let missing = L10n.lookup("这条调用记录没有保存这段原文。")
        let saved = requestedContent ?? (result.object == nil ? result.previewRaw : nil) ?? missing
        let before = (result.object?["before"] as? String) ?? missing
        switch name {
        case "edit_memory" where result.object?["changed"] as? Bool != false:
            return L10n.format("修改前：%@", [before]) + "\n" + L10n.format("修改后：%@", [saved])
        case "delete_memory":
            return before
        default:
            return saved
        }
    }

    static func preview(for event: ToolEvent, result: ToolEventParsedResult) -> String? {
        guard let raw = result.previewRaw else { return nil }
        guard let value = result.previewValue else {
            return readablePlainText(raw)
        }

        if let object = value as? [String: Any], object["error"] != nil {
            let message = scalarText(object["message"])
                ?? scalarText(object["error"])
                ?? L10n.lookup("工具执行失败")
            return clipped(L10n.format("失败：%@", [String(describing: message)]))
        }

        let name = event.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let object = value as? [String: Any] {
            switch name {
            case "search_conversations":
                if let results = object["results"] as? [Any] {
                    return L10n.format("找到 %@ 项结果", [String(describing: results.count)])
                }
            case "get_local_weather":
                return weatherSummary(object) ?? L10n.lookup("天气查询已完成")
            case "get_time_info":
                let date = scalarText(object["date"])
                let time = scalarText(object["time"])
                let timezone = scalarText(object["timezone"])
                let dateTime = [date, time].compactMap { $0 }.joined(separator: " ")
                return [dateTime.isEmpty ? nil : dateTime, timezone]
                    .compactMap { $0 }
                    .joined(separator: " · ")
            case "calculate":
                if let result = scalarText(object["result"]) {
                    return L10n.format("计算结果：%@", [String(describing: result)])
                }
            case "manage_reminders":
                if let items = object["items"] as? [Any] {
                    return L10n.format("找到 %@ 个提醒事项", [String(describing: items.count)])
                }
                if let reminder = object["reminder"] as? [String: Any],
                   let title = scalarText(reminder["title"]) {
                    let action = scalarText(object["action"])
                    let prefix: String
                    switch action {
                    case "created": prefix = L10n.lookup("已创建")
                    case "updated": prefix = L10n.lookup("已更新")
                    case "completed": prefix = L10n.lookup("已完成")
                    case "reopened": prefix = L10n.lookup("已重新打开")
                    default: prefix = L10n.lookup("已处理")
                    }
                    return "\(prefix)：\(title)"
                }
                if scalarText(object["action"]) == "deleted",
                   let title = scalarText(object["title"]) {
                    return L10n.format("已删除：%@", [String(describing: title)])
                }
            default:
                break
            }

            if let items = object["items"] as? [Any] {
                return L10n.format("找到 %@ 项结果", [String(describing: items.count)])
            }
            for key in ["summary", "message", "result", "text", "title"] {
                if let text = scalarText(object[key]), !text.isEmpty {
                    return clipped(text)
                }
            }
            if (object["success"] as? Bool) == true {
                return L10n.lookup("操作已完成")
            }
            return L10n.format("工具已完成，返回 %@ 项信息", [String(describing: object.count)])
        }
        if let values = value as? [Any] {
            return L10n.format("工具已完成，返回 %@ 项结果", [String(describing: values.count)])
        }
        return scalarText(value).map(clipped)
    }

    private static func weatherSummary(_ object: [String: Any]) -> String? {
        guard let current = object["current"] as? [String: Any] else { return nil }
        let code = (current["weather_code"] as? NSNumber)?.intValue
        var currentParts: [String] = []
        if let condition = localizedWeatherCondition(
            code: code,
            fallback: scalarText(current["condition"])
        ) {
            currentParts.append(condition)
        }
        if let temperature = measurement(current["temperature_c"], unit: "°C") {
            currentParts.append(temperature)
        }
        if let apparent = measurement(current["apparent_temperature_c"], unit: "°C") {
            currentParts.append(L10n.format("体感 %@", [String(describing: apparent)]))
        }
        if let humidity = measurement(current["relative_humidity_percent"], unit: "%") {
            currentParts.append(L10n.format("湿度 %@", [String(describing: humidity)]))
        }
        if let wind = measurement(current["wind_speed_kmh"], unit: " km/h") {
            currentParts.append(L10n.format("风速 %@", [String(describing: wind)]))
        }

        var lines: [String] = []
        if !currentParts.isEmpty {
            lines.append(L10n.lookup("当前：") + currentParts.joined(separator: " · "))
        }
        if let first = (object["forecast"] as? [[String: Any]])?.first {
            var forecastParts: [String] = []
            if let low = measurement(first["temperature_min_c"], unit: "°C"),
               let high = measurement(first["temperature_max_c"], unit: "°C") {
                forecastParts.append("\(low)～\(high)")
            }
            if let rain = measurement(
                first["precipitation_probability_max_percent"],
                unit: "%"
            ) {
                forecastParts.append(L10n.format("最高降雨概率 %@", [String(describing: rain)]))
            }
            if !forecastParts.isEmpty {
                lines.append(L10n.lookup("今天：") + forecastParts.joined(separator: " · "))
            }
        }
        return lines.isEmpty ? nil : lines.joined(separator: "\n")
    }

    private static func localizedWeatherCondition(code: Int?, fallback: String?) -> String? {
        switch code {
        case 0: return L10n.lookup("晴")
        case 1: return L10n.lookup("大致晴朗")
        case 2: return L10n.lookup("局部多云")
        case 3: return L10n.lookup("阴")
        case 45, 48: return L10n.lookup("有雾")
        case 51, 53, 55, 56, 57: return L10n.lookup("毛毛雨")
        case 61, 63, 65, 66, 67: return L10n.lookup("有雨")
        case 71, 73, 75, 77, 85, 86: return L10n.lookup("有雪")
        case 80, 81, 82: return L10n.lookup("阵雨")
        case 95, 96, 99: return L10n.lookup("雷雨")
        default: return fallback
        }
    }

    private static func measurement(_ value: Any?, unit: String) -> String? {
        guard let number = value as? NSNumber else { return nil }
        let double = number.doubleValue
        let text = abs(double.rounded() - double) < 0.05
            ? String(Int(double.rounded()))
            : String(format: "%.1f", double)
        return text + unit
    }

    private static func scalarText(_ value: Any?) -> String? {
        if let string = value as? String {
            let cleaned = string.trimmingCharacters(in: .whitespacesAndNewlines)
            return cleaned.isEmpty ? nil : cleaned
        }
        if let number = value as? NSNumber {
            return number.stringValue
        }
        return nil
    }

    private static func readablePlainText(_ raw: String) -> String {
        switch raw.lowercased() {
        case "deleted": return L10n.lookup("已删除")
        case "success", "completed": return L10n.lookup("操作已完成")
        default: return clipped(raw)
        }
    }

    private static func clipped(_ text: String) -> String {
        text.count > 240 ? String(text.prefix(240)) + "…" : text
    }
}

private struct ToolEventPresentationGroup: Identifiable {
    let events: [ToolEvent]

    var id: UUID {
        events[0].id
    }

    var isGroupedWebSearch: Bool {
        events.count > 1 && events.allSatisfy(isWebSearchToolEvent)
    }

    static func make(from toolEvents: [ToolEvent]) -> [ToolEventPresentationGroup] {
        var groups: [ToolEventPresentationGroup] = []
        var adjacentWebSearchEvents: [ToolEvent] = []

        func flushWebSearchEvents() {
            guard !adjacentWebSearchEvents.isEmpty else { return }
            groups.append(ToolEventPresentationGroup(events: adjacentWebSearchEvents))
            adjacentWebSearchEvents.removeAll(keepingCapacity: true)
        }

        for event in toolEvents {
            if isWebSearchToolEvent(event) {
                adjacentWebSearchEvents.append(event)
            } else {
                flushWebSearchEvents()
                groups.append(ToolEventPresentationGroup(events: [event]))
            }
        }
        flushWebSearchEvents()
        return groups
    }
}

struct ToolChatTypeface: ViewModifier {
    @Environment(AppModel.self) private var model
    let size: CGFloat
    func body(content: Content) -> some View {
        let points = size * CGFloat(model.preferences.chatFontScale)
        if let name = model.preferences.appFontPostScriptName, !name.isEmpty {
            content.font(.custom(name, fixedSize: points))
        } else {
            content.font(.system(size: points, weight: .regular))
        }
    }
}

/// Keep provider search outside the transcript's inline tool anchors: an event
/// can arrive between any two bytes of otherwise continuous Markdown.
private struct NativeSearchRow: View {
    @Environment(\.nativeChatRowDisclosureMotion) private var nativeDisclosureMotion
    let summary: NativeSearchSummary
    let links: [MessageCitationSource]
    let isStreaming: Bool
    @State private var expanded = false

    private var searching: Bool { isStreaming && summary.phase == .searching }

    private func label(citations: Int, results: Int) -> String {
        if searching { return L10n.lookup("正在联网搜索…") }
        if summary.phase == .failed { return L10n.lookup("联网搜索失败") }
        if summary.phase == .interrupted || summary.phase == .searching {
            return L10n.lookup("联网搜索已中断")
        }
        var parts: [String] = []
        if summary.phase == .completed {
            if let count = summary.queryCount, count > 1 {
                parts.append(L10n.format("%@ 次搜索", [String(count)]))
            } else { parts.append(L10n.lookup("已联网搜索")) }
        }
        if citations > 0 {
            parts.append(citations == 1 ? L10n.lookup("1 个来源") : L10n.format("%@ 个来源", [String(citations)]))
        } else if results > 0 {
            parts.append(results == 1 ? L10n.lookup("1 个网页结果") : L10n.format("%@ 个网页结果", [String(results)]))
        }
        return parts.isEmpty ? L10n.lookup("网页搜索") : parts.joined(separator: " · ")
    }

    var body: some View {
        let citations = links.filter(\.isNativeCitation)
        let results = links.filter { !$0.isNativeCitation }
        let title = label(citations: citations.count, results: results.count)
        VStack(alignment: .leading, spacing: 8) {
            let heading = HStack(spacing: 8) {
                Image(systemName: "globe")
                    .font(.system(size: 15, weight: .regular))
                    .frame(width: 20)
                Text(verbatim: title)
                    .modifier(ToolChatTypeface(size: 14))
                    .lineLimit(2)
                if !links.isEmpty { ToolDisclosureChevron(isExpanded: expanded) }
                if searching { ProgressView().controlSize(.mini) }
                Spacer(minLength: 0)
            }
            .foregroundStyle(summary.phase == .failed ? Color.red : Color.secondary)
            .contentShape(Rectangle())
            if links.isEmpty {
                heading.accessibilityElement(children: .ignore).accessibilityLabel(title)
            } else {
                Button {
                    guard DrawerInlineActionTapGate.allowsAction else { return }
                    ChatDisclosureMotion.animate(using: nativeDisclosureMotion) { expanded.toggle() }
                } label: { heading }
                .buttonStyle(.plain)
                .accessibilityLabel(title)
                .accessibilityHint(L10n.format("轻点%@工具结果", [L10n.lookup(expanded ? "收起" : "展开")]))
                if expanded {
                    VStack(alignment: .leading, spacing: 8) {
                        sourceList(citations, heading: L10n.lookup("来源"))
                        sourceList(results, heading: L10n.lookup("搜索结果"))
                    }
                    .padding(.leading, 28)
                    .transition(ChatDisclosureMotion.transition)
                }
            }
        }
        .padding(.vertical, 2)
        .frame(maxWidth: .infinity, alignment: .leading)
        .animation(ChatDisclosureMotion.animation, value: expanded)
    }

    @ViewBuilder
    private func sourceList(_ links: [MessageCitationSource], heading: String) -> some View {
        if !links.isEmpty {
            Text(verbatim: heading)
                .modifier(ToolChatTypeface(size: 12))
                .foregroundStyle(.secondary)
            ForEach(links) { page in
                Link(destination: page.url) {
                    VStack(alignment: .leading, spacing: 2) {
                        if !page.title.isEmpty {
                            Text(verbatim: page.title)
                                .modifier(ToolChatTypeface(size: 14))
                                .lineLimit(2)
                        }
                        Text(verbatim: page.title.isEmpty ? page.url.absoluteString : page.siteName)
                            .modifier(ToolChatTypeface(size: 12))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
            }
        }
    }
}

/// Some gateways send only source metadata with no usable text range. Leave
/// prose intact and make these references directly accessible below the answer.
private struct NativeSearchReferences: View {
    let links: [MessageCitationSource]
    let text: String
    let markdown: Bool

    private func missingSources() -> [MessageCitationSource] {
        var literals: MarkdownLiteralRanges?
        func present(_ token: String) -> Bool {
            guard let range = text.range(of: token, options: .literal) else { return false }
            if literals == nil { literals = MarkdownLiteralRanges(text, isStreaming: false) }
            return literals?.allowsMarker(at: range.lowerBound.utf16Offset(in: text)) == true
        }
        // A small screen cannot distinguish several truncated copies of the
        // same domain. All individual pages remain in the disclosure above.
        var seen = Set<String>()
        var missing: [MessageCitationSource] = []
        for source in links where source.isNativeCitation {
            guard !seen.contains(source.siteName) else { continue }
            if markdown {
                let url = source.url.absoluteString
                if present("](\(url))") || present("](<\(url)>)") || present("<\(url)>")
                    || source.nativeReferenceIDs?.contains(where: { present("[\($0)]") || present("](\($0))") }) == true {
                    continue
                }
            }
            seen.insert(source.siteName)
            missing.append(source)
            if missing.count == 2 { break }
        }
        return missing
    }

    var body: some View {
        let missing = missingSources()
        if !missing.isEmpty {
            HStack(spacing: 6) {
                ForEach(missing) { source in
                    Link(destination: source.url) {
                        HStack(spacing: 4) {
                            Image(systemName: "globe")
                            Text(verbatim: source.siteName)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.secondary)
                        .padding(.vertical, 4)
                        .padding(.horizontal, 7)
                        .background(Color(uiColor: .tertiarySystemFill), in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(source.title.isEmpty ? source.siteName : source.title + " · " + source.siteName)
                }
            }
        }
    }
}

private struct ToolEventsCard: View {
    let toolEvents: [ToolEvent]

    private var presentationGroups: [ToolEventPresentationGroup] {
        ToolEventPresentationGroup.make(from: toolEvents)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            ForEach(presentationGroups) { group in
                if group.isGroupedWebSearch {
                    WebSearchToolEventGroupRow(events: group.events)
                } else if let event = group.events.first {
                    ToolEventRow(event: event)
                }
            }
        }
        .padding(.vertical, 2)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct WebSearchToolEventGroupSummary {
    let eventCount: Int
    let runningCount: Int
    let failureCount: Int
    let webResultCount: Int

    init(presentations: [ToolEventResultPresentation]) {
        eventCount = presentations.count
        var runningCount = 0
        var failureCount = 0
        var webResultCount = 0
        for presentation in presentations {
            let event = presentation.event
            let result = presentation.result
            if event.status == .pending || event.status == .running {
                runningCount += 1
            }
            if result.hasError(for: event) {
                failureCount += 1
            }
            guard let items = result.object?["items"] as? [[String: Any]] else { continue }
            webResultCount += items.count {
                guard let rawURL = $0["url"] as? String else { return false }
                return URL(string: rawURL) != nil
            }
        }
        self.runningCount = runningCount
        self.failureCount = failureCount
        self.webResultCount = webResultCount
    }

    @MainActor var expandedSummary: String? {
        var parts: [String] = []
        if webResultCount > 0 {
            parts.append(L10n.format("返回 %@ 个网页结果", [String(describing: webResultCount)]))
        }
        if failureCount > 0 {
            parts.append(L10n.format("%@ 次失败", [String(describing: failureCount)]))
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    @MainActor var accessibilityStatus: String {
        var parts = [L10n.format("%@ 次搜索", [String(describing: eventCount)])]
        if webResultCount > 0 {
            parts.append(L10n.format("%@ 个网页结果", [String(describing: webResultCount)]))
        }
        if runningCount > 0 {
            parts.append(L10n.format("%@ 次进行中", [String(describing: runningCount)]))
        }
        if failureCount > 0 {
            parts.append(L10n.format("%@ 次失败", [String(describing: failureCount)]))
        }
        return parts.joined(separator: "，")
    }
}

private struct ToolDisclosureChevron: View {
    let isExpanded: Bool

    var body: some View {
        Image(systemName: "chevron.right")
            .font(.system(size: 11, weight: .medium))
            .rotationEffect(.degrees(isExpanded ? 90 : 0))
            .accessibilityHidden(true)
    }
}

private struct WebSearchToolEventGroupRow: View {
    @Environment(\.nativeChatRowDisclosureMotion) private var nativeDisclosureMotion
    let events: [ToolEvent]
    @State private var isExpanded = false

    var body: some View {
        let presentations = events.map { ToolEventResultPresentation(event: $0) }
        let summary = WebSearchToolEventGroupSummary(presentations: presentations)
        let headerColor: Color = summary.failureCount == events.count && summary.runningCount == 0
            ? .red : .secondary
        VStack(alignment: .leading, spacing: 8) {
            Button {
                guard DrawerInlineActionTapGate.allowsAction else { return }
                ChatDisclosureMotion.animate(using: nativeDisclosureMotion) {
                    isExpanded.toggle()
                }
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "globe")
                        .font(.system(size: 15, weight: .regular))
                        .frame(width: 20)
                    Text(summary.runningCount > 0 ? "正在联网搜索…" : L10n.format("浏览多个网站 · %@ 次搜索", [String(describing: events.count)]))
                        .modifier(ToolChatTypeface(size: 14))
                        .lineLimit(2)
                    ToolDisclosureChevron(isExpanded: isExpanded)
                    if summary.runningCount > 0 {
                        ProgressView()
                            .controlSize(.mini)
                    }
                    Spacer(minLength: 0)
                }
                .foregroundStyle(headerColor)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(L10n.format("浏览多个网站，%@", [String(describing: summary.accessibilityStatus)]))
            .accessibilityHint(L10n.format("轻点%@每次搜索", [isExpanded ? L10n.lookup("收起") : L10n.lookup("展开")]))

            if isExpanded {
                if let expandedSummary = summary.expandedSummary {
                    Text(expandedSummary)
                        .font(.system(size: 11))
                        .foregroundStyle(summary.failureCount > 0 ? Color.red : Color.secondary)
                        .padding(.leading, 28)
                }
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(presentations) { presentation in
                        ToolEventRow(
                            event: presentation.event,
                            usesGroupedWebSearchLabel: true,
                            parsedResult: presentation.result
                        )
                    }
                }
                .padding(.leading, 8)
                .transition(ChatDisclosureMotion.transition)
            }
        }
        .animation(ChatDisclosureMotion.animation, value: isExpanded)
    }
}

private struct ToolEventRow: View {
    @Environment(\.nativeChatRowDisclosureMotion) private var nativeDisclosureMotion
    let event: ToolEvent
    var usesGroupedWebSearchLabel = false
    var parsedResult: ToolEventParsedResult? = nil
    @State private var isExpanded = false

    private var normalizedName: String {
        event.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    private var arguments: [String: Any] {
        guard let raw = event.argumentsJSON,
              let data = raw.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return [:]
        }
        return object
    }

    private func argumentText(_ keys: String...) -> String? {
        let arguments = self.arguments
        for key in keys {
            if let value = arguments[key] as? String {
                let cleaned = value.trimmingCharacters(in: .whitespacesAndNewlines)
                if !cleaned.isEmpty { return cleaned }
            }
        }
        return nil
    }

    private var activityText: String {
        if isWebSearch {
            if let query = argumentText("query", "q", "search_query", "prompt") {
                if usesGroupedWebSearchLabel {
                    return L10n.format("查找 %@", [String(describing: query)])
                }
                return L10n.format("浏览多个网站查找 %@", [String(describing: query)])
            }
            return usesGroupedWebSearchLabel ? L10n.lookup("网页搜索") : L10n.lookup("浏览多个网站")
        }

        switch normalizedName {
        case "create_memory": return L10n.lookup("创建了记忆")
        case "edit_memory": return L10n.lookup("更新了记忆")
        case "delete_memory": return L10n.lookup("删除了记忆")
        case LocalToolName.sendFiles:
            switch event.status {
            case .pending, .running: return L10n.lookup("正在生成文件")
            case .complete: return L10n.lookup("文件已生成")
            case .failed: return L10n.lookup("文件生成失败")
            }
        case "read_assistant_file": return L10n.lookup("读取助手文件")
        case "edit_assistant_file": return L10n.lookup("编辑助手文件")
        case "read_user_notes": return L10n.lookup("读取便签")
        case "edit_user_notes": return L10n.lookup("编辑便签")
        case "get_time_info": return L10n.lookup("查询了时间")
        case "clipboard_tool": return L10n.lookup("使用了剪贴板")
        case "calculate": return L10n.lookup("进行了计算")
        case "search_conversations":
            if let query = argumentText("query", "q", "text") {
                return L10n.format("搜索对话查找 %@", [String(describing: query)])
            }
            return L10n.lookup("搜索了对话")
        case "text_to_speech": return L10n.lookup("生成了语音")
        case "get_local_weather":
            if let location = argumentText("location", "city") {
                return L10n.format("查询了 %@ 天气", [String(describing: location)])
            }
            return L10n.lookup("查询了天气")
        case "create_calendar_event": return L10n.lookup("创建了日历事件")
        case "manage_reminders":
            switch argumentText("action")?.lowercased() {
            case "list": return L10n.lookup("查看了提醒事项")
            case "create": return L10n.lookup("创建了提醒事项")
            case "update": return L10n.lookup("更新了提醒事项")
            case "complete": return L10n.lookup("更改了提醒事项状态")
            case "delete": return L10n.lookup("删除了提醒事项")
            default: return L10n.lookup("使用了提醒事项")
            }
        case "list_mocca_calendar_events": return L10n.lookup("查看了共享日历")
        case "create_mocca_calendar_event": return L10n.lookup("添加了共享日历事项")
        case "update_mocca_calendar_event": return L10n.lookup("更新了共享日历事项")
        case "delete_mocca_calendar_event": return L10n.lookup("删除了共享日历事项")
        case "生成图片":
            switch event.status {
            case .pending, .running:
                return event.metadata["source"] == NativeImageReplyPresentation.source
                    ? L10n.lookup(event.resultText ?? "等待图片回复") : L10n.lookup("正在生成图片")
            case .complete: return L10n.lookup("生成了图片")
            case .failed:
                if event.resultText == "已停止图片回复" {
                    return L10n.lookup("已停止图片回复")
                }
                return event.resultText ?? L10n.lookup("图片生成失败")
            }
        default: return event.metadata["mcp_display_name"] ?? event.name.replacingOccurrences(of: "_", with: " ")
        }
    }

    private var isWebSearch: Bool {
        isWebSearchToolEvent(event)
    }

    private var semanticIcon: String {
        if isWebSearch { return "globe" }
        switch normalizedName {
        case "create_memory", "edit_memory", "delete_memory":
            return "brain.head.profile"
        case LocalToolName.sendFiles: return "doc.badge.plus"
        case "read_assistant_file", "edit_assistant_file":
            return "doc.text"
        case "read_user_notes", "edit_user_notes":
            return "note.text"
        case "get_time_info":
            return "clock"
        case "clipboard_tool":
            return "doc.on.clipboard"
        case "calculate":
            return "function"
        case "search_conversations":
            return "magnifyingglass"
        case "text_to_speech":
            return "waveform"
        case "get_local_weather":
            return "cloud.sun"
        case "create_calendar_event",
             "list_mocca_calendar_events",
             "create_mocca_calendar_event",
             "update_mocca_calendar_event",
             "delete_mocca_calendar_event":
            return "calendar"
        case "manage_reminders":
            return "checklist"
        case "生成图片":
            return "photo"
        default:
            return "gearshape.2"
        }
    }

    private func accessibilityStatus(hasError: Bool) -> String {
        if hasError {
            return L10n.lookup("失败")
        }
        switch event.status {
        case .pending, .running: return L10n.lookup("进行中")
        case .complete: return L10n.lookup("已完成")
        case .failed: return L10n.lookup("失败")
        }
    }

    var body: some View {
        let result = parsedResult ?? ToolEventParsedResult(event: event)
        let hasError = result.hasError(for: event)
        let isMemory = MemoryToolRequest.names.contains(normalizedName)
        let showsMemoryChange = isMemory && !hasError && event.status == .complete && result.previewRaw != nil
        let detailPreview = showsMemoryChange
            ? (isExpanded ? ToolEventDetailFormatter.memoryChange(name: normalizedName, requestedContent: argumentText("content"), result: result) : nil)
            : ToolEventDetailFormatter.preview(for: event, result: result)
        let hasDetails = showsMemoryChange || detailPreview != nil
        let activityText: String = {
            if isMemory {
                if hasError { return L10n.lookup("记忆操作失败") }
                if event.status == .pending || event.status == .running {
                    switch normalizedName {
                    case "edit_memory": return "正在修改记忆…"
                    case "delete_memory": return "正在删除记忆…"
                    default: return "正在添加记忆…"
                    }
                }
                if normalizedName == "edit_memory", result.object?["changed"] as? Bool == false {
                    return L10n.lookup("记忆内容未变")
                }
            }
            if isWebSearch && (event.status == .pending || event.status == .running) { return "正在联网搜索…" }
            if event.status == .pending { return "正在准备调用工具…" }
            return self.activityText
        }()
        let statusColor: Color = hasError ? .red : .secondary
        let accessibilityStatus = self.accessibilityStatus(hasError: hasError)
        VStack(alignment: .leading, spacing: 4) {
            Button {
                guard hasDetails, DrawerInlineActionTapGate.allowsAction else { return }
                ChatDisclosureMotion.animate(using: nativeDisclosureMotion) {
                    isExpanded.toggle()
                }
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: semanticIcon)
                        .font(.system(size: 15, weight: .regular))
                        .frame(width: 20)
                    Text(activityText)
                        .modifier(ToolChatTypeface(size: 14))
                        .lineLimit(2)
                    if hasDetails {
                        ToolDisclosureChevron(isExpanded: isExpanded)
                    }
                    if event.status == .running || event.status == .pending {
                        ProgressView()
                            .controlSize(.mini)
                    }
                    Spacer(minLength: 0)
                }
                .foregroundStyle(statusColor)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("\(activityText)，\(accessibilityStatus)")
            .accessibilityHint(hasDetails ? L10n.format("轻点%@工具结果", [isExpanded ? L10n.lookup("收起") : L10n.lookup("展开")]) : "")

            if isExpanded, let detailPreview {
                Text(detailPreview)
                    .modifier(ToolChatTypeface(size: 13))
                    .foregroundStyle(statusColor)
                    .lineLimit(showsMemoryChange ? nil : 5)
                    .padding(.leading, 28)
                    .transition(ChatDisclosureMotion.transition)
            }
        }
        .animation(ChatDisclosureMotion.animation, value: isExpanded)
    }
}

private struct MessageEditSheet: View {
    @Bindable var draft: MessageEditDraft
    let onSave: (Bool) -> Bool
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var showsPhotos = false
    @State private var showsCamera = false
    @State private var showsFiles = false
    @State private var photos: [PhotosPickerItem] = []
    @State private var imagePreview: MessageImagePreviewPresentation?
    @State private var filePreview: URL?

    private var canSave: Bool {
        draft.importTask == nil && (!draft.attachments.isEmpty || !draft.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
    }

    var body: some View {
        MessageEditKeyboardLayout(
            text: $draft.text,
            roleTitle: L10n.lookup(draft.original.role == .user ? "编辑用户消息" : "编辑助手消息"),
            selectionTint: model.themeTextSelectionUIColor,
            strip: MessageEditAttachmentStrip(draft: draft, onPreview: preview,
                                             onRemove: { model.removeAttachment($0, from: draft) }),
            showsStrip: !draft.attachments.isEmpty || draft.importTask != nil,
            actions: actions
        )
        .ignoresSafeArea(.all, edges: .bottom)
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
        .messageImagePreview($imagePreview)
        .quickLookPreview($filePreview)
        .photosPicker(isPresented: $showsPhotos, selection: $photos, maxSelectionCount: 10,
                      selectionBehavior: .ordered, matching: .images)
        .onChange(of: photos) { _, selection in
            guard !selection.isEmpty else { return }
            photos = []
            let quality = model.preferences.userImageCompressionQuality
            startImport {
                for item in selection {
                    guard !Task.isCancelled else { break }
                    let data = try? await item.loadTransferable(type: Data.self)
                    guard !Task.isCancelled else { break }
                    let attachment: MessageAttachment?
                    if let data {
                        attachment = await AttachmentStore.prepareImage(data: data, id: UUID(), quality: quality)
                    } else { attachment = nil }
                    finishImage(attachment)
                }
            }
        }
        .fullScreenCover(isPresented: $showsCamera) {
            CameraPicker { image in
                let quality = model.preferences.userImageCompressionQuality
                startImport { finishImage(await AttachmentStore.prepareImage(image, id: UUID(), quality: quality)) }
            }
            .ignoresSafeArea()
        }
        .fileImporter(isPresented: $showsFiles, allowedContentTypes: [.item], allowsMultipleSelection: true) { result in
            switch result {
            case .success(let urls):
                guard !urls.isEmpty else { return }
                startImport { await model.importFiles(urls, into: draft) }
            case .failure(let error):
                if (error as NSError).code != NSUserCancelledError { draft.errorMessage = error.localizedDescription }
            }
        }
        .modifier(DuplicateFileConfirmationModifier(confirmation: draft.duplicateFiles))
        .modifier(LargeFileConfirmationModifier(confirmation: draft.largeFiles))
        .alert(L10n.lookup("附件"), isPresented: Binding(
            get: { draft.errorMessage != nil }, set: { if !$0 { draft.errorMessage = nil } }
        )) { Button(L10n.lookup("好"), role: .cancel) {} } message: {
            Text(draft.errorMessage ?? "")
        }
    }

    private func preview(_ attachment: MessageAttachment) {
        guard imagePreview == nil, filePreview == nil else { return }
        if attachment.kind == .image {
            let images = draft.attachments.filter { $0.kind == .image }
            guard let index = images.firstIndex(where: { $0.id == attachment.id }) else { return }
            imagePreview = MessageImagePreviewPresentation(
                images: images, initialIndex: index, thumbnailSize: MessageEditAttachmentStrip.thumbnailSize
            )
        } else if let url = attachment.localURL, url.isFileURL, FileManager.default.isReadableFile(atPath: url.path) {
            if QLPreviewController.canPreview(url as NSURL) {
                filePreview = url
            } else {
                draft.errorMessage = L10n.lookup("暂不支持预览此文件。")
            }
        } else {
            draft.errorMessage = L10n.format("无法读取文件“%@”", [attachment.fileName ?? L10n.lookup("文件")])
        }
    }

    private func startImport(_ work: @escaping @MainActor () async -> Void) {
        guard draft.importTask == nil else { return }
        draft.importTask = Task { @MainActor in
            defer { draft.importTask = nil }
            if !Task.isCancelled { await work() }
        }
    }

    private func finishImage(_ attachment: MessageAttachment?) {
        if Task.isCancelled {
            if let attachment { AttachmentStore.delete(attachment) }
        } else if let attachment {
            draft.attachments.append(attachment)
        } else {
            draft.errorMessage = L10n.lookup("无法添加这张图片，请重新选择。")
        }
    }

    private var actions: some View {
        HStack(spacing: 10) {
            NativeSymbolMenuButton(symbol: "plus", pointSize: 21, tintColor: .label,
                                   accessibilityLabel: L10n.lookup("添加附件")) {
                UIMenu(children: [
                    UIAction(title: L10n.lookup("文件"), image: UIImage(systemName: "folder")) { _ in showsFiles = true },
                    UIAction(title: L10n.lookup("拍照"), image: UIImage(systemName: "camera"),
                             attributes: UIImagePickerController.isSourceTypeAvailable(.camera) ? [] : .disabled) { _ in showsCamera = true },
                    UIAction(title: L10n.lookup("照片"), image: UIImage(systemName: "photo.on.rectangle")) { _ in showsPhotos = true }
                ])
            }
            .frame(width: 46, height: 46)
            .disabled(draft.importTask != nil)
            .accessibilityIdentifier("messageEditor.addAttachment")

            Button(L10n.lookup("保存")) {
                if onSave(false) { dismiss() }
                else { draft.errorMessage = L10n.lookup("未能保存这次编辑，请重试。") }
            }
            .buttonStyle(MessageEditButtonStyle(isPrimary: false))
            .disabled(!canSave)

            Button(L10n.lookup("发送")) {
                if onSave(true) { dismiss() }
            }
            .buttonStyle(MessageEditButtonStyle(isPrimary: true))
            .disabled(!canSave)
        }
    }
}

private struct MessageEditAttachmentStrip: View {
    static let thumbnailSize: CGFloat = 80
    static let cornerPadding: CGFloat = 12
    static let height = thumbnailSize + cornerPadding + 8

    let draft: MessageEditDraft
    let onPreview: (MessageAttachment) -> Void
    let onRemove: (MessageAttachment) -> Void

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            LazyHStack(spacing: 6) {
                ForEach(draft.attachments) { attachment in
                    Button { onPreview(attachment) } label: {
                        AttachmentThumbnail(attachment: attachment, size: Self.thumbnailSize, fileWidth: 120)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(L10n.lookup(attachment.kind == .image ? "预览图片" : "预览文件"))
                    .accessibilityValue(attachment.fileName ?? L10n.lookup("附件"))
                    .padding([.top, .trailing], Self.cornerPadding)
                    .overlay(alignment: .topTrailing) {
                        Button { onRemove(attachment) } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 24, weight: .semibold))
                                .foregroundStyle(.white, Color.black.opacity(0.65))
                                .frame(width: 48, height: 48)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(L10n.lookup("移除附件"))
                        .accessibilityValue(attachment.fileName ?? L10n.lookup("附件"))
                    }
                }
                if draft.importTask != nil {
                    ProgressView().frame(width: Self.thumbnailSize, height: Self.thumbnailSize)
                        .accessibilityLabel(L10n.lookup("正在添加附件"))
                }
            }
            .padding(.horizontal, 12)
        }
        .accessibilityIdentifier("messageEditor.attachments")
    }
}

/// One native layout owns the editor and footer as the sheet and keyboard move.
/// This avoids a second keyboard-inset animation inside the SwiftUI content.
private struct MessageEditKeyboardLayout<Actions: View>: UIViewControllerRepresentable {
    @Binding var text: String
    let roleTitle: String
    let selectionTint: UIColor
    let strip: MessageEditAttachmentStrip
    let showsStrip: Bool
    let actions: Actions

    func makeUIViewController(context: Context) -> MessageEditKeyboardLayoutController<Actions> {
        MessageEditKeyboardLayoutController(text: $text, roleTitle: roleTitle, selectionTint: selectionTint, strip: strip, showsStrip: showsStrip, actions: actions)
    }

    func updateUIViewController(_ controller: MessageEditKeyboardLayoutController<Actions>, context: Context) {
        controller.update(text: $text, roleTitle: roleTitle, selectionTint: selectionTint, showsStrip: showsStrip, actions: actions)
    }
}

private final class MessageEditKeyboardLayoutController<Actions: View>: UIViewController {
    private let textBinding: MultilineTextViewBinding
    private let titleLabel = UILabel()
    private let textView = UITextView()
    private let editorSurface = UIView()
    private let stripHost: UIHostingController<MessageEditAttachmentStrip>
    private var showsStrip: Bool
    private var stripHeight: NSLayoutConstraint?
    private let actionsHost: UIHostingController<Actions>

    init(text: Binding<String>, roleTitle: String, selectionTint: UIColor,
         strip: MessageEditAttachmentStrip, showsStrip: Bool, actions: Actions) {
        self.showsStrip = showsStrip
        stripHost = UIHostingController(rootView: strip)
        stripHost.safeAreaRegions = []
        textBinding = MultilineTextViewBinding(text)
        actionsHost = UIHostingController(rootView: actions)
        super.init(nibName: nil, bundle: nil)
        // The keyboard guide below is the sole owner of keyboard avoidance.
        actionsHost.safeAreaRegions = []
        actionsHost.sizingOptions = .intrinsicContentSize
        titleLabel.text = roleTitle
        textBinding.attach(to: textView)
        textView.tintColor = selectionTint
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    #if DEBUG || TOP_EDGE_DIAGNOSTICS
    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        ChatBottomTrace.log("EDIT_SHEET_WILL_DISAPPEAR")
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        ChatBottomTrace.log("EDIT_SHEET_DID_DISAPPEAR")
    }
    #endif

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .clear
        titleLabel.font = UIFontMetrics(forTextStyle: .title3).scaledFont(for: .systemFont(ofSize: 20, weight: .semibold))
        titleLabel.adjustsFontForContentSizeCategory = true
        titleLabel.numberOfLines = 0
        titleLabel.textColor = .label
        titleLabel.accessibilityTraits.insert(.header)
        titleLabel.setContentCompressionResistancePriority(.required, for: .vertical)

        textView.font = .systemFont(ofSize: 17)
        textView.textColor = .label
        textView.backgroundColor = .clear
        editorSurface.backgroundColor = UIColor { traits in
            // Keep the editor surface consistent in the floating and expanded sheet.
            UIColor.secondarySystemBackground.resolvedColor(
                with: UITraitCollection(userInterfaceStyle: traits.userInterfaceStyle)
            )
        }
        editorSurface.layer.cornerRadius = 18
        editorSurface.layer.cornerCurve = .continuous
        editorSurface.clipsToBounds = true
        textView.textContainerInset = UIEdgeInsets(top: 22, left: 14, bottom: 22, right: 14)
        textView.contentInsetAdjustmentBehavior = .never
        textView.keyboardDismissMode = .interactive
        textView.setContentCompressionResistancePriority(.defaultLow, for: .vertical)

        for child in [titleLabel, editorSurface] {
            child.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(child)
        }
        textView.translatesAutoresizingMaskIntoConstraints = false
        editorSurface.addSubview(textView)
        addChild(stripHost)
        stripHost.view.translatesAutoresizingMaskIntoConstraints = false
        stripHost.view.backgroundColor = .clear
        editorSurface.addSubview(stripHost.view)
        stripHost.didMove(toParent: self)
        stripHost.view.isHidden = !showsStrip
        stripHeight = stripHost.view.heightAnchor.constraint(equalToConstant: showsStrip ? MessageEditAttachmentStrip.height : 0)
        stripHeight?.isActive = true

        addChild(actionsHost)
        actionsHost.view.backgroundColor = .clear
        actionsHost.view.translatesAutoresizingMaskIntoConstraints = false
        actionsHost.view.setContentHuggingPriority(.required, for: .vertical)
        view.addSubview(actionsHost.view)
        actionsHost.didMove(toParent: self)

        NSLayoutConstraint.activate([
            titleLabel.topAnchor.constraint(equalTo: view.topAnchor, constant: 24),
            // Match the text container's 14 pt inset plus 5 pt line padding.
            titleLabel.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 39),
            titleLabel.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -39),
            editorSurface.topAnchor.constraint(equalTo: titleLabel.bottomAnchor, constant: 12),
            editorSurface.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 20),
            editorSurface.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -20),
            editorSurface.bottomAnchor.constraint(equalTo: actionsHost.view.topAnchor, constant: -12),
            textView.topAnchor.constraint(equalTo: editorSurface.topAnchor),
            textView.leadingAnchor.constraint(equalTo: editorSurface.leadingAnchor),
            textView.trailingAnchor.constraint(equalTo: editorSurface.trailingAnchor),
            textView.bottomAnchor.constraint(equalTo: stripHost.view.topAnchor),
            stripHost.view.leadingAnchor.constraint(equalTo: editorSurface.leadingAnchor),
            stripHost.view.trailingAnchor.constraint(equalTo: editorSurface.trailingAnchor),
            stripHost.view.bottomAnchor.constraint(equalTo: editorSurface.bottomAnchor),
            actionsHost.view.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 20),
            actionsHost.view.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -20),
            actionsHost.view.heightAnchor.constraint(greaterThanOrEqualToConstant: 46),
            actionsHost.view.bottomAnchor.constraint(equalTo: view.keyboardLayoutGuide.topAnchor, constant: -6)
        ])
    }

    func update(text: Binding<String>, roleTitle: String, selectionTint: UIColor, showsStrip: Bool, actions: Actions) {
        if self.showsStrip != showsStrip {
            self.showsStrip = showsStrip
            stripHost.view.isHidden = !showsStrip
            stripHeight?.constant = showsStrip ? MessageEditAttachmentStrip.height : 0
        }
        titleLabel.text = roleTitle
        textView.tintColor = selectionTint
        textBinding.update(text, in: textView)
        actionsHost.rootView = actions
    }
}

private struct MessageEditButtonStyle: ButtonStyle {
    let isPrimary: Bool
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.body.weight(isPrimary ? .semibold : .medium))
            .foregroundStyle(isPrimary ? Color.white : Color.primary)
            .padding(.horizontal, 24)
            .padding(.vertical, 9)
            .frame(maxWidth: .infinity, minHeight: 46)
            .background {
                if isPrimary {
                    TintedGlassCapsule(background: .black)
                } else {
                    GlassSurface(shape: Capsule())
                }
            }
            .frame(minHeight: 46)
            .contentShape(Rectangle())
            .opacity(isEnabled ? (configuration.isPressed ? 0.75 : 1) : 0.4)
    }
}

struct ActivityShareSheet: UIViewControllerRepresentable {
    let items: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}

private final class DrawerTapGate {
    var suppressedUntil = Date.distantPast
}

/// Resolves only the nearest UIScrollView ancestor of the zero-sized probe
/// embedded in the drawer list. This structurally excludes the chat transcript
/// and every unrelated scroll view without scanning the window hierarchy.
private struct DrawerListScrollViewProbe: UIViewRepresentable {
    let topReturnCoordinator: DrawerListTopReturnCoordinator

    func makeUIView(context: Context) -> DrawerListScrollViewProbeUIView {
        DrawerListScrollViewProbeUIView(
            topReturnCoordinator: topReturnCoordinator
        )
    }

    func updateUIView(
        _ uiView: DrawerListScrollViewProbeUIView,
        context: Context
    ) {
        uiView.update(topReturnCoordinator: topReturnCoordinator)
        uiView.scheduleResolution()
    }

    static func dismantleUIView(
        _ uiView: DrawerListScrollViewProbeUIView,
        coordinator: ()
    ) {
        uiView.detach()
    }
}

@MainActor
private final class DrawerListScrollViewProbeUIView: UIView {
    private var topReturnCoordinator: DrawerListTopReturnCoordinator
    private weak var resolvedScrollView: UIScrollView?
    private var resolutionScheduled = false
    private var resolutionGeneration: UInt64 = 0

    init(topReturnCoordinator: DrawerListTopReturnCoordinator) {
        self.topReturnCoordinator = topReturnCoordinator
        super.init(frame: .zero)
        isUserInteractionEnabled = false
        backgroundColor = .clear
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func didMoveToSuperview() {
        super.didMoveToSuperview()
        scheduleResolution()
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil {
            detach()
        } else {
            scheduleResolution()
        }
    }

    func update(topReturnCoordinator: DrawerListTopReturnCoordinator) {
        guard self.topReturnCoordinator !== topReturnCoordinator else { return }
        detach()
        self.topReturnCoordinator = topReturnCoordinator
    }

    func scheduleResolution() {
        guard window != nil else { return }
        if let nearestScrollView = nearestAncestorScrollView() {
            attach(to: nearestScrollView)
            return
        }
        if resolvedScrollView != nil {
            detach()
        }
        guard !resolutionScheduled else { return }
        resolutionScheduled = true
        resolutionGeneration &+= 1
        let generation = resolutionGeneration
        DispatchQueue.main.async { [weak self] in
            guard let self,
                  self.resolutionGeneration == generation else { return }
            self.resolutionScheduled = false
            guard self.window != nil else { return }
            self.resolveScrollView()
        }
    }

    func detach() {
        resolutionGeneration &+= 1
        resolutionScheduled = false
        if let resolvedScrollView {
            resolvedScrollView.panGestureRecognizer.removeTarget(
                self,
                action: #selector(scrollViewPanStateDidChange(_:))
            )
            topReturnCoordinator.unregister(
                resolvedScrollView,
                owner: self
            )
        }
        resolvedScrollView = nil
    }

    private func resolveScrollView() {
        guard window != nil,
              let scrollView = nearestAncestorScrollView() else { return }
        attach(to: scrollView)
    }

    private func nearestAncestorScrollView() -> UIScrollView? {
        var ancestor = superview
        while let current = ancestor {
            if let scrollView = current as? UIScrollView {
                return scrollView
            }
            ancestor = current.superview
        }
        return nil
    }

    private func attach(to scrollView: UIScrollView) {
        guard resolvedScrollView !== scrollView else {
            topReturnCoordinator.register(scrollView, owner: self)
            return
        }
        detach()
        resolvedScrollView = scrollView
        scrollView.panGestureRecognizer.addTarget(
            self,
            action: #selector(scrollViewPanStateDidChange(_:))
        )
        topReturnCoordinator.register(scrollView, owner: self)
    }

    @objc
    private func scrollViewPanStateDidChange(
        _ recognizer: UIPanGestureRecognizer
    ) {
        guard recognizer.state == .began,
              let resolvedScrollView,
              recognizer === resolvedScrollView.panGestureRecognizer else {
            return
        }
        topReturnCoordinator.nativePanDidBegin(in: resolvedScrollView)
    }
}

private struct SidebarBackgroundLoadRequest: Hashable {
    let isEnabled: Bool
    let reference: String?
}

private struct SidebarBackgroundView: View, @preconcurrency Equatable {
    @Environment(AppModel.self) private var model
    @State private var backgroundImage: UIImage?
    let referenceWidth: CGFloat

    /// Drawer progress changes in the parent on every animation frame, but the
    /// fixed background's own input does not. Environment observation and the
    /// image-loading state still invalidate this view when their values change.
    static func == (lhs: SidebarBackgroundView, rhs: SidebarBackgroundView) -> Bool {
        lhs.referenceWidth == rhs.referenceWidth
    }

    var body: some View {
        let surface = Color(uiColor: model.themeSurfaceUIColor)
        let loadRequest = SidebarBackgroundLoadRequest(
            isEnabled: model.preferences.sidebarBackgroundEnabled,
            reference: model.preferences.sidebarBackground
        )
        let backgroundOpacity = UserPreferences.clamp(
            model.preferences.sidebarBackgroundOpacity,
            min: 0.0,
            max: 1.0
        )
        let maskFraction = 1 - backgroundOpacity
        let topOpacity = 0.40 * maskFraction
        let bottomOpacity = maskFraction

        GeometryReader { proxy in
            let size = proxy.size
            let resolvedReferenceWidth = min(max(referenceWidth, 1), size.width)
            ZStack(alignment: .topLeading) {
                surface
                if loadRequest.isEnabled, let backgroundImage {
                    let sourceWidth = max(backgroundImage.size.width, 1)
                    let sourceHeight = max(backgroundImage.size.height, 1)
                    let imageScale = max(
                        resolvedReferenceWidth / sourceWidth,
                        size.height / sourceHeight
                    )
                    let renderedWidth = sourceWidth * imageScale
                    let renderedHeight = sourceHeight * imageScale

                    Image(uiImage: backgroundImage)
                        .resizable()
                        .frame(width: renderedWidth, height: renderedHeight)
                        .offset(
                            x: (resolvedReferenceWidth - renderedWidth) / 2,
                            y: (size.height - renderedHeight) / 2
                        )
                    Color.black.opacity(0.04)
                        .frame(width: size.width, height: size.height)
                    LinearGradient(
                        colors: [
                            surface.opacity(topOpacity),
                            surface.opacity(bottomOpacity)
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                    .frame(width: size.width, height: size.height)
                }
            }
            .frame(width: size.width, height: size.height, alignment: .topLeading)
        }
        // Own the full trailing extension here. A frame around this view can
        // center the narrower GeometryReader and leave half the extension
        // uncovered beside the main panel's rounded corner.
        .frame(width: referenceWidth, alignment: .leading)
        .clipped()
        .allowsHitTesting(false)
        .accessibilityHidden(true)
        .task(id: loadRequest) {
            guard loadRequest.isEnabled else {
                backgroundImage = nil
                return
            }
            backgroundImage = AssistantMediaStore.image(
                for: loadRequest.reference
            )
        }
    }
}

private struct ConversationDrawer: View {
    let width: CGFloat
    let motion: DrawerContentMotionModifier
    let backgroundTrailingExtension: CGFloat
    let safeAreaInsets: EdgeInsets
    let gestureActivity: DrawerGestureActivity
    let topReturnCoordinator: DrawerListTopReturnCoordinator
    let onRequestClose: () -> Void
    let onRequestCloseAfterConversationReady: (UUID) -> Void
    var isPinnedLayout = false

    var body: some View {
        Group {
            if PadSidebar.isEnabled {
                NativeAdaptiveSidebarContent(
                    motion: motion,
                    width: width,
                    isPinnedLayout: isPinnedLayout,
                    gestureActivity: gestureActivity,
                    topReturnCoordinator: topReturnCoordinator,
                    onRequestClose: onRequestClose,
                    onRequestCloseAfterConversationReady: onRequestCloseAfterConversationReady
                )
                .equatable()
            } else {
                ConversationDrawerContent(
                    width: width,
                    safeAreaInsets: safeAreaInsets,
                    gestureActivity: gestureActivity,
                    topReturnCoordinator: topReturnCoordinator,
                    onRequestClose: onRequestClose,
                    onRequestCloseAfterConversationReady: onRequestCloseAfterConversationReady
                )
                .equatable()
                .modifier(motion)
                .background(alignment: .leading) {
                    SidebarBackgroundView(referenceWidth: width + backgroundTrailingExtension)
                        .equatable()
                }
            }
        }
        .scrollDisabled(gestureActivity.active)
    }
}

/// One content-only group keeps fade/parallax out of the list's layout.
/// SwiftUI owns both effects, so a later content commit cannot restore the
/// old marker opacity over an imperative CALayer write.
private struct DrawerContentMotionModifier: ViewModifier {
    let progress: CGFloat
    let settleProgress: DrawerDetachedMainPanelProgress
    var fingerProgress: DrawerFingerTrackingProgress? = nil

    func body(content: Content) -> some View {
        // A vertical-list takeover may keep the list's model at its endpoint
        // while the existing spring finishes. Follow that remaining visual
        // phase here, without sending it back through the list's layout.
        let visualProgress = min(max(settleProgress.progress ?? fingerProgress?.progress ?? progress, 0), 1)
        content
            .compositingGroup()
            .visualEffect { effect, _ in
                effect
                    .opacity(0.35 + 0.65 * visualProgress)
                    .offset(x: -24 * (1 - visualProgress))
            }
    }
}

/// A process-lifetime A/B switch. The diagnostic branch removes only the
/// visible conversation-title Text surface while retaining the exact row,
/// identity, hit target, selection background, unread dot, and menus.
private enum DrawerTitleSurfaceDiagnostic {
    #if DEBUG || TOP_EDGE_DIAGNOSTICS
    static let hidesConversationTitles = ProcessInfo.processInfo.arguments.contains(
        "-diagnoseDrawerTitleSurfaceHidden"
    )
    #else
    static let hidesConversationTitles = false
    #endif
}

private enum DrawerConversationListMode: Hashable {
    case oneToOne
    case group
}

/// The ordinary and group lists have separate scroll identities and, on
/// iOS 18 and later, separate position bindings. Changing assistants resets
/// only the ordinary list.
private struct DrawerConversationListPositionOwner<Content: View>: View {
    let mode: DrawerConversationListMode
    let assistantID: UUID
    let content: Content

    init(
        mode: DrawerConversationListMode,
        assistantID: UUID,
        @ViewBuilder content: () -> Content
    ) {
        self.mode = mode
        self.assistantID = assistantID
        self.content = content()
    }

    @ViewBuilder
    var body: some View {
        if #available(iOS 18.0, *) {
            IOS18DrawerConversationListPositionOwner(
                mode: mode,
                assistantID: assistantID,
                content: content
            )
        } else {
            content.id(mode == .oneToOne ? assistantID : nil)
        }
    }
}

@available(iOS 18.0, *)
private struct IOS18DrawerConversationListPositionOwner<Content: View>: View {
    let mode: DrawerConversationListMode
    let assistantID: UUID
    let content: Content
    @State private var oneToOnePosition = ScrollPosition(edge: .top)
    @State private var groupPosition = ScrollPosition(edge: .top)

    var body: some View {
        Group {
            switch mode {
            case .oneToOne:
                content
                    .id(mode)
                    .scrollPosition($oneToOnePosition)
            case .group:
                content
                    .id(mode)
                    .scrollPosition($groupPosition)
            }
        }
        .onChange(of: assistantID) { _, _ in
            var transaction = Transaction()
            transaction.disablesAnimations = true
            withTransaction(transaction) {
                oneToOnePosition.scrollTo(edge: .top)
            }
        }
    }
}

private struct DrawerBottomActionsPalette {
    let background: Color
    let foreground: Color

    init(theme: ThemePaletteID, customARGB: Int, colorScheme: ColorScheme) {
        let selectedARGB: Int
        switch theme {
        case .defaultPalette:
            selectedARGB = 0xff1a1a1c
        case .custom:
            selectedARGB = customARGB
        default:
            selectedARGB = colorScheme == .dark
                ? theme.darkAccentARGB
                : theme.lightAccentARGB
        }
        let opaqueARGB = 0xff000000 | (selectedARGB & 0x00ffffff)
        background = Color(argb: opaqueARGB) ?? .black

        func linear(_ channel: Int) -> Double {
            let value = Double(channel) / 255
            return value <= 0.04045
                ? value / 12.92
                : pow((value + 0.055) / 1.055, 2.4)
        }
        let luminance = 0.2126 * linear((opaqueARGB >> 16) & 0xff)
            + 0.7152 * linear((opaqueARGB >> 8) & 0xff)
            + 0.0722 * linear(opaqueARGB & 0xff)
        foreground = luminance > 0.179 ? .black : .white
    }
}

extension View {
    // Keep the visible glass inside the original, larger interaction frame.
    @ViewBuilder
    func moccaInteractiveGlass<S: Shape>(in shape: S, backgroundOpacity: Double = 0,
                                         enabled: Bool = true) -> some View {
        if enabled {
            if #available(iOS 26.0, *) {
                let base = Color(uiColor: .systemBackground)
                self.background(shape.fill(base.opacity(backgroundOpacity)))
                    .glassEffect(.regular.tint(base.opacity(backgroundOpacity * 0.18)).interactive(), in: shape)
            } else {
                self.background(GlassSurface(shape: shape, backgroundOpacity: backgroundOpacity))
            }
        } else {
            self
        }
    }
}

private struct DrawerActionsGlass: ViewModifier {
    let background: Color

    @ViewBuilder
    func body(content: Content) -> some View {
        if #available(iOS 26.0, *) {
            content.glassEffect(.regular.tint(background.opacity(0.88)).interactive(), in: Capsule())
        } else {
            content.background(TintedGlassCapsule(background: background))
        }
    }
}

private struct TintedGlassCapsule: View {
    let background: Color

    var body: some View {
        if #available(iOS 26.0, *) {
            Capsule()
                .fill(.clear)
                .glassEffect(
                    .regular.tint(background.opacity(0.88)),
                    in: Capsule()
                )
        } else {
            Capsule()
                .fill(background)
                .overlay(Capsule().strokeBorder(.white.opacity(0.18), lineWidth: 0.8))
        }
    }
}

private struct ConversationDrawerContent: View, @preconcurrency Equatable {
    @Environment(AppModel.self) private var model
    @Environment(\.legibilityWeight) private var titleLegibility
    @Environment(\.colorScheme) private var colorScheme
    @State private var dateContext = DrawerDateContext()
    @State private var assistantsExpanded = false
    @State private var groupChatMode = false
    @State private var conversationToRename: Conversation?
    @State private var renameTitle = ""
    @State private var conversationToDelete: Conversation?
    // This reference intentionally is not observable. Extending the tap gate
    // during every drag sample must not invalidate the heavy drawer subtree.
    @State private var drawerTapGate = DrawerTapGate()
    let width: CGFloat
    let safeAreaInsets: EdgeInsets
    let gestureActivity: DrawerGestureActivity
    let topReturnCoordinator: DrawerListTopReturnCoordinator
    let onRequestClose: () -> Void
    let onRequestCloseAfterConversationReady: (UUID) -> Void
    var usesNativeSidebarNavigation = false

    static func == (lhs: ConversationDrawerContent, rhs: ConversationDrawerContent) -> Bool {
        lhs.width == rhs.width
            && lhs.usesNativeSidebarNavigation == rhs.usesNativeSidebarNavigation
            && lhs.safeAreaInsets.top == rhs.safeAreaInsets.top
            && lhs.safeAreaInsets.bottom == rhs.safeAreaInsets.bottom
            && lhs.safeAreaInsets.leading == rhs.safeAreaInsets.leading
            && lhs.safeAreaInsets.trailing == rhs.safeAreaInsets.trailing
            && lhs.topReturnCoordinator === rhs.topReturnCoordinator
            && lhs.gestureActivity === rhs.gestureActivity
    }

    private var sourceConversations: [Conversation] {
        if groupChatMode {
            return model.conversations.filter { $0.groupAssistantIDs.count >= 2 }
        }
        return model.visibleConversations
    }

    private func conversationDateGroups(for conversations: [Conversation]) -> [ConversationDateGroup] {
        let calendar = dateContext.calendar
        let grouped = Dictionary(grouping: conversations) {
            calendar.startOfDay(for: $0.updatedAt)
        }
        return grouped.keys.sorted(by: >).map { day in
            ConversationDateGroup(
                day: day,
                conversations: (grouped[day] ?? []).sorted {
                    if $0.updatedAt == $1.updatedAt {
                        return $0.createdAt > $1.createdAt
                    }
                    return $0.updatedAt > $1.updatedAt
                }
            )
        }
    }

    private func datedListRows(for conversations: [Conversation]) -> [DrawerDatedListEntry] {
        var entries: [DrawerDatedListEntry] = []
        // Limit how many rows the lazy stack prepares together, including when
        // an import puts hundreds of conversations under a single day.
        let batchSize = 4
        for group in conversationDateGroups(for: conversations) {
            entries.append(.day(group.day))
            for start in stride(from: 0, to: group.conversations.count, by: batchSize) {
                let end = min(start + batchSize, group.conversations.count)
                entries.append(.titles(group.day, start, group.conversations[start..<end]))
            }
        }
        return entries
    }

    var body: some View {
        let bottomActionsPalette = DrawerBottomActionsPalette(
            theme: model.preferences.themePaletteID,
            customARGB: model.preferences.customThemeColorARGB,
            colorScheme: colorScheme
        )

        GeometryReader { geometry in
        VStack(spacing: 0) {
            if !usesNativeSidebarNavigation {
            HStack {
                Text("Mocca")
                    .font(.system(size: 28, weight: .bold, design: .rounded))
                Spacer()
                searchLauncher
            }
            .padding(.leading, 24)
            .padding(.trailing, 15)
            // Match the chat header's center while preserving the 64pt
            // footprint below the safe area and the search button's center X.
            .padding(.top, safeAreaInsets.top + 8)
            .padding(.bottom, 6)
            }

            if usesNativeSidebarNavigation {
                searchLauncher.padding(.horizontal, 16).padding(.top, 10)
            }

            Button {
                guard !isDrawerTapSuppressed else { return }
                model.performListItemHaptic()
                withAnimation(.easeOut(duration: 0.26)) {
                    assistantsExpanded.toggle()
                    if assistantsExpanded {
                        groupChatMode = false
                    }
                }
            } label: {
                HStack(spacing: 12) {
                    AssistantAvatarView(profile: model.currentAssistant, size: usesNativeSidebarNavigation ? 32 : 40)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(model.currentAssistant.name)
                            .font(.system(size: 16, weight: .semibold))
                            .lineLimit(1)
                        Text(L10n.lookup("当前助手"))
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Image(systemName: "chevron.down")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.secondary)
                        // Keep both disclosure rotations centered under search.
                        .frame(width: 24, height: 24)
                        .rotationEffect(.degrees(assistantsExpanded ? 180 : 0))
                        .animation(.easeOut(duration: 0.26), value: assistantsExpanded)
                }
                .padding(.leading, 8)
                .padding(.trailing, 12)
                .frame(height: 58)
                .background(
                    assistantsExpanded
                        ? Color.primary.opacity(0.045)
                        : Color.clear,
                    in: RoundedRectangle(cornerRadius: 17, style: .continuous)
                )
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .padding(.horizontal, 16)
            .padding(.top, 12)
            .padding(.bottom, 5)
            .accessibilityIdentifier("drawer.assistants.toggle")

            if assistantsExpanded {
                assistantList(viewportHeight: geometry.size.height)
                    .padding(.horizontal, 18)
                    .padding(.bottom, 12)
                    .transition(.opacity)
            }

            Button {
                guard !isDrawerTapSuppressed else { return }
                model.performListItemHaptic()
                withAnimation(.easeOut(duration: 0.26)) {
                    assistantsExpanded = false
                    groupChatMode.toggle()
                }
            } label: {
                HStack(spacing: 12) {
                    Image(systemName: "bubble.left.and.bubble.right")
                        .font(.system(size: 16, weight: .medium))
                        .foregroundStyle(Color.primary.opacity(0.82))
                        .frame(width: usesNativeSidebarNavigation ? 32 : 40, height: 36)
                    Text(L10n.lookup("群聊"))
                        .font(.system(size: 16, weight: .semibold))
                    Spacer()
                    Image(systemName: "chevron.down")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 24, height: 24)
                        .rotationEffect(.degrees(groupChatMode ? 180 : 0))
                        .animation(.easeOut(duration: 0.26), value: groupChatMode)
                }
                .padding(.leading, 8)
                .padding(.trailing, 12)
                .frame(height: 52)
                .background(
                    groupChatMode
                        ? Color.primary.opacity(0.045)
                        : Color.clear,
                    in: RoundedRectangle(cornerRadius: 17, style: .continuous)
                )
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .padding(.horizontal, 16)
            .padding(.bottom, 5)
            .accessibilityIdentifier("drawer.group.toggle")

            if usesNativeSidebarNavigation {
                Divider()
                    .padding(.horizontal, 16)
                    .padding(.top, 4)
            }

            ZStack(alignment: .bottom) {
                DrawerConversationListPositionOwner(
                    mode: groupChatMode ? .group : .oneToOne,
                    assistantID: model.currentAssistantID
                ) {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 5) {
                    let filteredConversations = sourceConversations
                    let menuLabels = DrawerTitleMenuLabels()
                    if filteredConversations.isEmpty {
                        VStack(spacing: 10) {
                            Image(systemName: groupChatMode ? "bubble.left.and.bubble.right" : "text.bubble")
                                .font(.system(size: 26, weight: .medium))
                                .foregroundStyle(.tertiary)
                            Text(emptyListText)
                                .font(.system(size: 14))
                                .foregroundStyle(.secondary)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.top, 38)
                    } else if model.preferences.showChatListDate {
                        ForEach(datedListRows(for: filteredConversations)) { entry in
                            VStack(alignment: .leading, spacing: 5) {
                                switch entry {
                                case .day(let day):
                                    Text(dateLabel(for: day))
                                        .font(.system(size: 13, weight: .semibold))
                                        .foregroundStyle(.secondary)
                                        .padding(.horizontal, 12)
                                        .padding(.top, 10)
                                        .padding(.bottom, 2)
                                case .titles(_, _, let conversations):
                                    ForEach(conversations) { conversation in
                                        DrawerConversationSelection(conversationID: conversation.id) { isSelected in
                                            conversationRow(conversation, isSelected: isSelected, menuLabels: menuLabels)
                                        }
                                    }
                                }
                            }
                        }
                    } else {
                        Text(groupChatMode ? L10n.lookup("群聊") : L10n.lookup("最近"))
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 12)
                            .padding(.bottom, 2)
                        ForEach(filteredConversations) { conversation in
                            DrawerConversationSelection(conversationID: conversation.id) { isSelected in
                                conversationRow(conversation, isSelected: isSelected, menuLabels: menuLabels)
                            }
                        }
                    }
                        }
                        .padding(.horizontal, 12)
                        // Start the resting section title exactly below the
                        // fixed 24 pt fade while keeping the gap minimal.
                        .padding(.top, 24)
                        // Keep the final topic fully reachable above the floating
                        // capsule while allowing the list to remain visible behind
                        // and below it, like ChatGPT's iPhone sidebar.
                        .padding(.bottom, safeAreaInsets.bottom + 90)
                        .background(alignment: .topLeading) {
                            DrawerListScrollViewProbe(
                                topReturnCoordinator: topReturnCoordinator
                            )
                            .frame(width: 0, height: 0)
                            .allowsHitTesting(false)
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .modifier(DrawerTopScrollEdgeEffectModifier())
                }
                // The Group Chat button keeps its own chevron/background motion,
                // but replacing a scroll identity must not cross-fade two lists.
                .animation(nil, value: groupChatMode)

                if usesNativeSidebarNavigation {
                    NativeSidebarFooter(
                        showsGroupCreator: groupChatMode,
                        onCreateGroup: {
                            guard !isDrawerTapSuppressed else { return }
                            model.openNewGroupChatCreator()
                        },
                        onFavorites: {
                            guard !isDrawerTapSuppressed else { return }
                            model.performListItemHaptic()
                            model.isFavoritesPresented = true
                        },
                        onSettings: {
                            guard !isDrawerTapSuppressed else { return }
                            model.performListItemHaptic()
                            model.isSettingsPresented = true
                        }
                    )
                } else {
                HStack(spacing: 0) {
                    if groupChatMode {
                        Button {
                            guard !isDrawerTapSuppressed else { return }
                            model.performListItemHaptic()
                            model.openNewGroupChatCreator()
                        } label: {
                            Image(systemName: "plus")
                                .font(.system(size: 21, weight: .regular))
                                .foregroundStyle(Color.primary.opacity(0.72))
                                .frame(width: 52, height: 52)
                                .moccaInteractiveGlass(in: Circle(), backgroundOpacity: 0.18)
                                .contentShape(Circle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(L10n.lookup("创建群聊"))
                        .accessibilityIdentifier("drawer.createGroupChat")
                        .transition(.opacity)
                    }

                    Spacer(minLength: 0)

                    HStack(spacing: 2) {
                        Button {
                            guard !isDrawerTapSuppressed else { return }
                            model.performListItemHaptic()
                            model.isFavoritesPresented = true
                        } label: {
                            Image(systemName: "bookmark")
                                .font(.system(size: 18, weight: .medium))
                                .frame(width: 42, height: 42)
                                .contentShape(Circle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(L10n.lookup("bookmarks.title"))

                        Button {
                            guard !isDrawerTapSuppressed else { return }
                            model.performListItemHaptic()
                            model.isSettingsPresented = true
                        } label: {
                            Image(systemName: "gearshape")
                                .font(.system(size: 18, weight: .medium))
                                .frame(width: 42, height: 42)
                                .contentShape(Circle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(L10n.lookup("设置"))
                    }
                    .padding(.horizontal, 5)
                    .frame(height: 52)
                    .foregroundStyle(bottomActionsPalette.foreground)
                    .modifier(DrawerActionsGlass(background: bottomActionsPalette.background))
                }
                .padding(.horizontal, 14)
                .padding(.top, 6)
                .padding(.bottom, safeAreaInsets.bottom + 8)
                .zIndex(1)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        }
        .frame(width: width)
        .frame(maxHeight: .infinity)
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.significantTimeChangeNotification)) { _ in
            refreshDateContext()
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
            refreshDateContext()
        }
        .simultaneousGesture(
            DragGesture(minimumDistance: 10)
                .onChanged { value in
                    if abs(value.translation.width) > 8 || abs(value.translation.height) > 8 {
                        suppressDrawerTaps(for: 0.20)
                    }
                }
                .onEnded { _ in
                    suppressDrawerTaps(for: 0.28)
                }
        )
        .alert(L10n.lookup("重命名聊天"), isPresented: renameBinding) {
            TextField(L10n.lookup("聊天标题"), text: $renameTitle)
            Button(L10n.lookup("取消"), role: .cancel) {
                conversationToRename = nil
                renameTitle = ""
            }
            Button(L10n.lookup("保存")) {
                if let conversationToRename {
                    model.renameConversation(conversationToRename.id, title: renameTitle)
                }
                conversationToRename = nil
                renameTitle = ""
            }
        }
        .alert(L10n.lookup("删除聊天"), isPresented: deleteBinding) {
            Button(L10n.lookup("取消"), role: .cancel) {
                conversationToDelete = nil
            }
            Button(L10n.lookup("删除"), role: .destructive) {
                if let conversationToDelete {
                    model.deleteConversation(conversationToDelete.id)
                }
                conversationToDelete = nil
            }
        } message: {
            if let conversationToDelete {
                Text(L10n.format("删除“%@”及其中的消息？", [String(describing: conversationToDelete.title)]))
            }
        }
    }

    private func assistantList(viewportHeight: CGFloat) -> some View {
        let assistants = model.assistants
        let contentHeight = CGFloat(assistants.count) * 44 + CGFloat(max(0, assistants.count - 1)) * 5
        // Keep the drawer header, group entry, conversation area and bottom
        // actions visible, including on shorter or keyboard-reduced screens.
        let reservedHeight = safeAreaInsets.top + safeAreaInsets.bottom + 64 + 75 + 57 + 144 + 12
            + (usesNativeSidebarNavigation ? 58 : 0)
        let preferredHeight: CGFloat = 7 * 44 + 6 * 5
        let maximumHeight = max(44, min(preferredHeight, viewportHeight - reservedHeight))
        return ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 5) {
                    ForEach(assistants) { assistant in
                        assistantRow(assistant)
                            .id(assistant.id)
                    }
                }
            }
            .scrollBounceBehavior(.always, axes: .vertical)
            .accessibilityIdentifier("drawer.assistants.list")
            .onAppear {
                proxy.scrollTo(model.currentAssistantID, anchor: .center)
            }
        }
        .frame(height: min(contentHeight, maximumHeight))
    }

    private var searchLauncher: some View {
        ChatSearchLauncher(nativeSidebar: usesNativeSidebarNavigation, groupMode: groupChatMode, canOpen: {
            !isDrawerTapSuppressed
        }, onSelected: onRequestClose)
    }

    private var emptyListText: String {
        return groupChatMode ? L10n.lookup("还没有群聊") : L10n.lookup("还没有聊天")
    }

    private var isDrawerTapSuppressed: Bool {
        gestureActivity.active || Date() < drawerTapGate.suppressedUntil
            || (usesNativeSidebarNavigation && !DrawerInlineActionTapGate.allowsAction)
    }

    private func suppressDrawerTaps(for seconds: TimeInterval) {
        drawerTapGate.suppressedUntil = Date().addingTimeInterval(seconds)
    }

    private func assistantRow(_ assistant: AssistantProfile) -> some View {
        Button {
            guard !isDrawerTapSuppressed else { return }
            model.performListItemHaptic()
            let shouldClose = usesNativeSidebarNavigation || !model.preferences.keepSidebarOpenOnAssistantTap
            withAnimation(.easeOut(duration: 0.22)) {
                assistantsExpanded = false
            }
            let previousConversationID = model.selectedConversationID
            model.selectAssistant(assistant.id, closeDrawer: false)
            if shouldClose {
                let selectedConversationID = model.selectedConversationID
                if selectedConversationID == previousConversationID {
                    onRequestClose()
                } else {
                    onRequestCloseAfterConversationReady(selectedConversationID)
                }
            }
        } label: {
            HStack(spacing: 12) {
                AssistantAvatarView(profile: assistant, size: 34)
                Text(assistant.name)
                    .font(.system(size: 15, weight: .medium))
                    .lineLimit(1)
                Spacer(minLength: 8)
                if assistant.id == model.currentAssistantID {
                    Circle()
                        .fill(Color.accentColor)
                        .frame(width: 6, height: 6)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 10)
            .frame(height: 44)
            .background(
                assistant.id == model.currentAssistantID
                    ? Color.primary.opacity(0.055)
                    : Color.clear
            )
            .clipShape(RoundedRectangle(cornerRadius: 15, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("drawer.assistant.\(assistant.id.uuidString)")
        .contextMenu {
            Button {
                model.settingsEntryPoint = .assistantManagement
            } label: {
                Label(L10n.lookup("管理助手"), systemImage: "slider.horizontal.3")
            }
        }
    }

    private var renameBinding: Binding<Bool> {
        Binding(
            get: { conversationToRename != nil },
            set: { isPresented in
                if !isPresented {
                    conversationToRename = nil
                    renameTitle = ""
                }
            }
        )
    }

    private var deleteBinding: Binding<Bool> {
        Binding(
            get: { conversationToDelete != nil },
            set: { isPresented in
                if !isPresented {
                    conversationToDelete = nil
                }
            }
        )
    }

    private func beginRename(_ conversation: Conversation) {
        conversationToRename = conversation
        renameTitle = conversation.title
    }

    private func refreshDateContext() {
        let current = DrawerDateContext()
        if current != dateContext { dateContext = current }
    }

    private func dateLabel(for day: Date) -> String {
        let calendar = dateContext.calendar
        if calendar.isDate(day, inSameDayAs: dateContext.today) { return L10n.lookup("今天") }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: dateContext.today),
           calendar.isDate(day, inSameDayAs: yesterday) { return L10n.lookup("昨天") }
        let format: Date.FormatStyle = calendar.component(.year, from: day) == calendar.component(.year, from: dateContext.today)
            ? .dateTime.month().day()
            : .dateTime.year().month().day()
        return day.formatted(format)
    }

    private func selectConversationFromDrawer(_ conversationID: UUID) {
        guard !isDrawerTapSuppressed else { return }
        model.performListItemHaptic()
        let shouldClose = usesNativeSidebarNavigation || !model.preferences.keepSidebarOpenOnTopicTap
        // Reopening the mounted conversation preserves its history window and
        // reading position. Other navigation entry points still select normally.
        if model.selectedConversationID == conversationID {
            if shouldClose { onRequestClose() }
            return
        }
        let previousConversationID = model.selectedConversationID
        let isSwitchingConversation = previousConversationID != conversationID
        if shouldClose, isSwitchingConversation {
            VersionFlashTrace.begin(
                oldConversationID: previousConversationID,
                targetConversationID: conversationID
            )
        }
        selectConversationWithoutAnimation(conversationID, closeDrawer: false)
        // A row can become obsolete if the backing collection is replaced
        // while the drawer stays mounted. Never turn a rejected stale-ID
        // selection into a misleading drawer close.
        guard model.selectedConversationID == conversationID else { return }
        VersionFlashTrace.record(
            "SELECTION_COMMIT"
                + " conv=\(VersionFlashTrace.identifierToken(conversationID))"
                + " req=\(model.conversationBottomReturnRequest)"
        )
        if shouldClose {
            if isSwitchingConversation {
                onRequestCloseAfterConversationReady(conversationID)
            } else {
                onRequestClose()
            }
        }
    }

    private func conversationRow(
        _ conversation: Conversation,
        isSelected: Bool,
        menuLabels: DrawerTitleMenuLabels
    ) -> some View {
        let id = conversation.id
        let title = conversation.title
        let displayTitle = conversation.localizedDisplayTitle
        let isGroup = conversation.groupAssistantIDs.count >= 2
        // UIKit and SwiftUI snap some enlarged glyph baselines to different
        // pixels. Other font presets keep the original SwiftUI text layout.
        let scale = model.preferences.chatFontScale
        let useCompactTitle = abs(scale - 1.0) < 0.000001 || abs(scale - 1.05) < 0.000001
        return Button {
            selectConversationFromDrawer(id)
        } label: {
            Group {
                if UIDevice.current.userInterfaceIdiom == .phone && useCompactTitle && !isGroup &&
                    (isSelected || !model.unreadReplyConversationIDs.contains(id)) &&
                    !DrawerTitleSurfaceDiagnostic.hidesConversationTitles && titleLegibility != .bold {
                    DrawerPlainTitle(
                        text: displayTitle,
                        pointSize: 18 * CGFloat(model.preferences.chatFontScale),
                        selected: isSelected
                    )
                    // Match the gap and the minimum spacer after an ordinary title.
                    .padding(.trailing, 14)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(displayTitle)
                } else {
                    HStack(spacing: 8) {
                        if isGroup {
                            Image(systemName: "bubble.left.and.bubble.right")
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(.secondary)
                        }
                        if DrawerTitleSurfaceDiagnostic.hidesConversationTitles {
                            Color.clear
                                .frame(width: 1, height: 22)
                                .accessibilityLabel(title)
                        } else {
                            Text(displayTitle)
                                .font(.system(
                                    size: 18 * CGFloat(model.preferences.chatFontScale),
                                    weight: isSelected ? .medium : .regular
                                ))
                                .lineLimit(1)
                        }
                        Spacer(minLength: 6)
                        DrawerUnreadReplyIndicator(
                            conversationID: id,
                            isSelected: isSelected
                        )
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 12)
            .frame(height: 46)
            .background(
                isSelected
                    ? Color.primary.opacity(0.055)
                    : Color.clear
            )
            .clipShape(RoundedRectangle(cornerRadius: 15, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        // Selection is observed by DrawerConversationSelection. Update the
        // mounted row in place instead of replacing its lazy layout node
        // while the drawer is moving or an assistant list is collapsing.
        .id(
            ConversationDrawerRowIdentity(
                conversationID: id,
                title: title
            )
        )
        .contextMenu {
            Button {
                if let conversation = model.conversation(for: id) { beginRename(conversation) }
            } label: {
                Label(menuLabels.rename, systemImage: "pencil")
            }

            Button {
                model.regenerateConversationTitle(id)
            } label: {
                Label(menuLabels.regenerate, systemImage: "arrow.clockwise")
            }

            Button(role: .destructive) {
                conversationToDelete = model.conversation(for: id)
            } label: {
                Label(menuLabels.delete, systemImage: "trash")
            }
        }
    }

    private func selectConversationWithoutAnimation(_ id: UUID, closeDrawer: Bool) {
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            model.selectConversation(id, closeDrawer: closeDrawer)
        }
    }
}

/// Selection changes belong to the mounted rows, not the list's filtering and
/// date grouping. Keep row identity and actions inside the supplied content.
/// The shared selection value may still update other visible row leaves.
private struct DrawerConversationSelection<Content: View>: View {
    @Environment(AppModel.self) private var model
    let conversationID: UUID
    @ViewBuilder let content: (Bool) -> Content

    var body: some View {
        content(model.selectedConversationID == conversationID)
    }
}

/// Only a day or calendar change invalidates date grouping when the app returns
/// to the foreground. Selection and drawer motion do not own this input.
private struct DrawerDateContext: Equatable {
    let calendar: Calendar
    let today: Date

    init(now: Date = .now, calendar: Calendar = .current) {
        self.calendar = calendar
        today = calendar.startOfDay(for: now)
    }
}

private enum DrawerDatedListEntry: Identifiable {
    enum ID: Hashable {
        case day(Date)
        case titles(Date, Int)
    }

    case day(Date)
    case titles(Date, Int, ArraySlice<Conversation>)

    var id: ID {
        switch self {
        case .day(let day): .day(day)
        case .titles(let day, let start, _): .titles(day, start)
        }
    }
}

private struct ConversationDateGroup: Identifiable {
    let day: Date
    let conversations: [Conversation]
    var id: Date { day }
}

private struct DrawerTopScrollEdgeEffectModifier: ViewModifier {
    @ViewBuilder
    func body(content: Content) -> some View {
        if #available(iOS 26.0, *) {
            content
                // The drawer list has a local clipped viewport rather than a
                // screen safe-area edge, so the native scroll-edge style has
                // no underlap region here. Fade only the rendered viewport;
                // this does not inset content or observe scrolling.
                .mask(alignment: .top) {
                    VStack(spacing: 0) {
                        LinearGradient(
                            colors: [Color.white.opacity(0), Color.white],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                        .frame(height: 24)

                        Rectangle().fill(Color.white)
                    }
                }
        } else {
            content
        }
    }
}

/// Observe reply completion at the dot, outside list filtering/grouping and
/// row identity. Other dots can re-evaluate when the shared unread set changes;
/// the containing list and titles do not need that dependency.
private struct DrawerUnreadReplyIndicator: View {
    @Environment(AppModel.self) private var model
    let conversationID: UUID
    let isSelected: Bool

    var body: some View {
        if !isSelected && model.unreadReplyConversationIDs.contains(conversationID) {
            Circle()
                .fill(Color.accentColor)
                .frame(width: 5, height: 5)
        }
    }
}

@MainActor
private struct DrawerTitleMenuLabels {
    let rename = L10n.lookup("重命名")
    let regenerate = L10n.lookup("重新生成标题")
    let delete = L10n.lookup("删除")
}

/// The fixed-height row supplies its width. A single native label can reuse
/// that geometry without measuring the title as a variable-height text view.
private struct DrawerPlainTitle: UIViewRepresentable {
    let text: String
    let pointSize: CGFloat
    let selected: Bool

    func makeUIView(context: Context) -> UILabel {
        let label = UILabel()
        label.textColor = .label
        label.lineBreakMode = .byTruncatingTail
        label.isUserInteractionEnabled = false
        return label
    }

    func updateUIView(_ label: UILabel, context: Context) {
        label.text = text
        label.font = .systemFont(ofSize: pointSize, weight: selected ? .medium : .regular)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: UILabel, context: Context) -> CGSize? {
        proposal.width.map { CGSize(width: $0, height: proposal.height ?? 46) }
    }
}

private struct ConversationDrawerRowIdentity: Hashable {
    let conversationID: UUID
    // A renamed conversation must get a fresh lazy-row render node. Without
    // the title in this identity, the persisted value can change while the
    // drawer keeps displaying its cached label until the app is relaunched.
    let title: String
}

private struct FavoriteMessagesView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""

    private var items: [FavoriteMessageItem] {
        let normalizedQuery = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let allItems = model.conversations.flatMap { conversation in
            (model.conversationMessageStore[conversation.id] ?? []).compactMap { message -> FavoriteMessageItem? in
                guard message.reactions.bookmarkedAt != nil else { return nil }
                return FavoriteMessageItem(conversation: conversation, message: message)
            }
        }
        let filtered = normalizedQuery.isEmpty
            ? allItems
            : allItems.filter {
                $0.conversation.title.localizedCaseInsensitiveContains(normalizedQuery)
                    || $0.message.text.localizedCaseInsensitiveContains(normalizedQuery)
            }
        return filtered.sorted {
            ($0.message.reactions.bookmarkedAt ?? $0.message.createdAt) > ($1.message.reactions.bookmarkedAt ?? $1.message.createdAt)
        }
    }

    private var searchBar: some View {
        HStack(spacing: 10) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)
            TextField(L10n.lookup("搜索收藏"), text: $query)
                .textInputAutocapitalization(.never)
                .accessibilityIdentifier("favorites.search")
            if !query.isEmpty {
                Button {
                    query = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(L10n.lookup("清除搜索"))
            }
        }
        .padding(.horizontal, 14)
        .frame(height: 48)
        .background(Color(uiColor: .secondarySystemBackground))
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .padding(.horizontal, 16)
        .padding(.top, 8)
        .padding(.bottom, 10)
    }

    var body: some View {
        let favorites = items
        NavigationStack {
            List {
                ForEach(favorites) { item in
                    FavoriteMessageCard(item: item) {
                        model.performListItemHaptic()
                        var transaction = Transaction()
                        transaction.disablesAnimations = true
                        let didSelect = withTransaction(transaction) {
                            model.selectConversation(
                                item.conversation.id,
                                targeting: item.message.id,
                                usesCoveredViewportTransition: true,
                                closeDrawer: false
                            )
                        }
                        guard didSelect else { return }
                        withAnimation(.easeInOut(duration: 0.22)) {
                            model.setDrawerPresented(false, playHaptic: false)
                        }
                        dismiss()
                    } onRemove: {
                        model.performCardHaptic()
                        model.toggleMessageBookmark(item.message.id)
                    }
                    .listRowSeparator(.hidden)
                    .listRowInsets(EdgeInsets(top: 3, leading: 16, bottom: 3, trailing: 16))
                    .listRowBackground(Color.clear)
                }
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            .overlay {
                if favorites.isEmpty {
                    ContentUnavailableView(
                        query.isEmpty ? L10n.lookup("还没有收藏") : L10n.lookup("没有匹配的收藏"),
                        systemImage: "bookmark",
                        description: Text(query.isEmpty ? L10n.lookup("长按消息选择收藏后，会出现在这里。") : L10n.lookup("换个关键词再试试。"))
                    )
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .scrollContentTopBar { searchBar }
            .background(Color(uiColor: model.themeSurfaceUIColor).ignoresSafeArea())
            .navigationTitle(L10n.lookup("bookmarks.title"))
            .navigationBarTitleDisplayMode(.inline)
            .scrollingNavigationBarBackground()
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button(L10n.lookup("完成")) {
                        dismiss()
                    }
                        .foregroundStyle(.primary)
                }
            }
        }
        .tint(Color(uiColor: model.themeActionUIColor))
    }
}

private struct FavoriteMessageItem: Identifiable {
    let conversation: Conversation
    let message: ChatMessage

    var id: UUID { message.id }
}

private struct FavoriteMessageCard: View {
    @Environment(AppModel.self) private var model
    let item: FavoriteMessageItem
    let onOpen: () -> Void
    let onRemove: () -> Void

    private var timestampText: String {
        let date = item.message.reactions.bookmarkedAt ?? item.message.createdAt
        return date.formatted(.dateTime.month(.twoDigits).day(.twoDigits).hour().minute())
    }

    private var assistant: AssistantProfile {
        model.assistantProfile(id: item.message.groupID)
            ?? model.assistantProfile(id: item.conversation.assistantID)
            ?? item.conversation.groupAssistantIDs.lazy
                .compactMap { model.assistantProfile(id: $0) }
                .first
            ?? model.currentAssistant
    }

    private var themeActionColor: Color {
        Color(uiColor: model.themeActionUIColor)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 7) {
                AssistantAvatarView(profile: assistant, size: 24)
                Text(item.conversation.localizedDisplayTitle)
                    .font(.system(size: 13, weight: .semibold))
                    .lineLimit(1)
                Spacer(minLength: 6)
                Text(timestampText)
                    .font(.system(size: 10))
                    .foregroundStyle(.tertiary)
                Button(action: onRemove) {
                    Image(systemName: "bookmark.fill")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(themeActionColor)
                        .frame(width: 26, height: 26)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(L10n.lookup("取消收藏"))
            }

            Text(item.message.textForReading.trimmingCharacters(in: .whitespacesAndNewlines))
                .font(.system(size: 14))
                .lineSpacing(2)
                .foregroundStyle(.primary)
                .lineLimit(5)
                .multilineTextAlignment(.leading)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(uiColor: .secondarySystemBackground))
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .contentShape(Rectangle())
        .onTapGesture(perform: onOpen)
    }
}

// Only the drawer list and the native panel's interaction wrapper observe
// gesture ownership. Event handlers keep their existing ordering and gates.
@MainActor @Observable private final class DrawerGestureActivity {
    var active = false
}
private struct DrawerInteractionMainPanelHost: View {
    let model: AppModel
    let drawerWidth: CGFloat
    let cornerRadius: CGFloat
    let activity: DrawerGestureActivity
    let tracker: DrawerPresentationProgressTracker
    let onOpenDrawer: () -> Void
    let onCloseDrawer: () -> Void
    let isConversationDrawerClosePending: (UUID) -> Bool
    let onConversationContentReady: (UUID) -> Void
    var isPinnedLayout = false
    var sidebarIsVisible = false
    var isSettling = false

    var body: some View {
        DrawerLiveMainPanelHost(model: model, drawerWidth: drawerWidth,
            cornerRadius: cornerRadius, isInteractionBlocked: isPinnedLayout
                ? (activity.active || isSettling) : (model.isDrawerPresented || activity.active),
            tracker: tracker, onOpenDrawer: onOpenDrawer, onCloseDrawer: onCloseDrawer,
            isConversationDrawerClosePending: isConversationDrawerClosePending,
            onConversationContentReady: onConversationContentReady,
            isPinnedLayout: isPinnedLayout, sidebarIsVisible: sidebarIsVisible)
    }
}

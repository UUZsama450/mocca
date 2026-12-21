import Foundation
#if canImport(UIKit)
import SwiftUI
import UIKit
import UniformTypeIdentifiers
#endif

struct ComposerInputIdentity: Hashable, Sendable {
    let conversationID: UUID
    let resetRevision: Int
}

enum ComposerPastePolicy {
    static let longPasteCharacterThreshold = 5_000

    static func shouldOfferAttachment(for text: String) -> Bool {
        text.index(text.startIndex, offsetBy: longPasteCharacterThreshold, limitedBy: text.endIndex) != nil
    }

    static func identicalText(_ lhs: String, _ rhs: String) -> Bool {
        lhs.utf16.elementsEqual(rhs.utf16)
    }

    static func shouldSubmitReturn(
        replacement: String, enterToSend: Bool, isPasting: Bool, isComposing: Bool
    ) -> Bool {
        enterToSend && replacement == "\n" && !isPasting && !isComposing
    }
}

/// Captures an edit intent without changing the draft. UTF-16 ranges match
/// UITextInput; the threshold above deliberately counts Swift Characters.
struct ComposerPasteSnapshot: Sendable {
    let token: UUID
    let identity: ComposerInputIdentity
    let revision: UInt64
    let originalText: String
    let selection: NSRange
    let pastedText: String

    func matches(
        token currentToken: UUID?, identity currentIdentity: ComposerInputIdentity,
        revision currentRevision: UInt64, text currentText: String, selection currentSelection: NSRange
    ) -> Bool {
        guard token == currentToken, identity == currentIdentity, revision == currentRevision,
              selection == currentSelection,
              ComposerPastePolicy.identicalText(originalText, currentText) else { return false }
        let length = originalText.utf16.count
        return selection.location >= 0 && selection.length >= 0
            && selection.location <= length && selection.length <= length - selection.location
    }
}

#if canImport(UIKit)
@MainActor
final class ComposerLongPasteRequest: Identifiable {
    let id: UUID
    let text: String
    let originalText: String
    let identity: ComposerInputIdentity
    fileprivate let snapshot: ComposerPasteSnapshot
    fileprivate let shouldRestoreFocus: Bool
    private weak var host: ComposerInputTextView?
    private var isFinished = false

    fileprivate init(host: ComposerInputTextView, snapshot: ComposerPasteSnapshot) {
        self.host = host
        self.snapshot = snapshot
        id = snapshot.token
        text = snapshot.pastedText
        originalText = snapshot.originalText
        identity = snapshot.identity
        shouldRestoreFocus = host.isFirstResponder
    }

    var isValid: Bool {
        !isFinished && host?.canResolve(self) == true
    }

    @discardableResult
    func insertAsText() -> Bool {
        guard isValid, let host else { return false }
        isFinished = true
        return host.resolve(self, insertText: true)
    }

    @discardableResult
    func finishAsAttachment() -> Bool {
        guard isValid, let host else { return false }
        isFinished = true
        return host.resolve(self, insertText: false)
    }

    func cancel() {
        guard !isFinished else { return }
        isFinished = true
        host?.cancel(self)
    }
}

struct ComposerInputHeightEdit: Equatable {
    let id = UUID()
    let targetShellHeight: CGFloat
}

struct ComposerHeightPresentation: Equatable {
    let identity: ComposerInputIdentity
    let targetShellHeight: CGFloat
    let shellHeight: CGFloat
    var additionalMessageClearance: CGFloat = 0
    var inputEdit: ComposerInputHeightEdit?

    var bottomClearance: CGFloat {
        Self.bottomClearance(for: shellHeight, additionalMessageClearance: additionalMessageClearance)
    }
    // Extra visual space must not increase the existing streaming motion lag.
    var bottomFollowClearance: CGFloat { max(0, Self.bottomClearance(for: shellHeight) - shellHeight) }
    var isAnimating: Bool {
        abs(shellHeight - targetShellHeight) > 0.01
    }

    static func bottomClearance(for shellHeight: CGFloat, additionalMessageClearance: CGFloat = 0) -> CGFloat {
        max(110, shellHeight + 12) + additionalMessageClearance
    }
}

private struct ComposerHeightPresentationKey: EnvironmentKey {
    static let defaultValue: ComposerHeightPresentation? = nil
}

extension EnvironmentValues {
    var composerHeightPresentation: ComposerHeightPresentation? {
        get { self[ComposerHeightPresentationKey.self] }
        set { self[ComposerHeightPresentationKey.self] = newValue }
    }
}

/// Only explicit shell controls (such as group reply options) interpolate.
/// Text edits publish their final geometry in a nonanimated transaction.
struct ComposerShellGeometry: AnimatableModifier {
    let identity: ComposerInputIdentity?
    nonisolated var shellHeight: CGFloat
    let targetShellHeight: CGFloat
    let additionalMessageClearance: CGFloat
    let inputEdit: ComposerInputHeightEdit?

    nonisolated var animatableData: CGFloat {
        get { shellHeight }
        set { shellHeight = newValue }
    }

    func body(content: Content) -> some View {
        content.environment(\.composerHeightPresentation, identity.map {
            ComposerHeightPresentation(identity: $0, targetShellHeight: targetShellHeight,
                shellHeight: shellHeight, additionalMessageClearance: additionalMessageClearance,
                inputEdit: inputEdit.flatMap {
                    abs($0.targetShellHeight - targetShellHeight) <= 0.5 ? $0 : nil
                })
        })
    }
}

/// A send-time snapshot; never observes keyboard or layout frames.
struct ComposerSendOrigin: Equatable, Sendable {
    let windowID: ObjectIdentifier
    let bubbleTop: CGFloat
}

@MainActor
final class ComposerSendSource {
    weak var input: ComposerInputTextView?

    func snapshot(for identity: ComposerInputIdentity, readsFromStart: Bool = false) -> ComposerSendOrigin? {
        guard let input, input.identity == identity, !input.isRetired,
              readsFromStart || input.permitsSendOriginSnapshot,
              let window = input.window else { return nil }
        // Align the new bubble's text with the visible editor text. The bubble
        // already supplies 12 points of vertical text padding.
        let point = CGPoint(x: input.bounds.minX,
                            y: input.bounds.minY + input.textContainerInset.top - 12)
        let top = input.convert(point, to: window).y
        guard top.isFinite else { return nil }
        return ComposerSendOrigin(windowID: ObjectIdentifier(window), bubbleTop: top)
    }
}

// Observes contact for the iOS 17 press effect while UIKit owns text editing gestures.
private final class LegacyEditorContactObserver: UIGestureRecognizer {
    var onChange: ((Bool) -> Void)?
    private var origin: CGPoint?

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        guard origin == nil, touches.count == 1, let touch = touches.first else {
            finishContact()
            return
        }
        origin = touch.location(in: view?.window)
        onChange?(true)
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
        guard let origin, let position = touches.first?.location(in: view?.window) else { return }
        // Match the SwiftUI long press's default travel tolerance.
        if hypot(position.x - origin.x, position.y - origin.y) > 10 { finishContact() }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) { finishContact() }
    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) { finishContact() }

    override func reset() {
        super.reset()
        releaseContact()
    }

    private func finishContact() {
        releaseContact()
        state = .failed
    }

    private func releaseContact() {
        guard origin != nil else { return }
        origin = nil
        onChange?(false)
    }

    override func canPrevent(_ other: UIGestureRecognizer) -> Bool { false }
    override func canBePrevented(by other: UIGestureRecognizer) -> Bool { false }
}

struct ComposerNativeTextInput: UIViewRepresentable {
    @Binding var text: String
    // UIKit owns editing focus. An older SwiftUI render must never
    // resign and immediately reacquire the editor after a tap.
    let onFocusChange: (Bool) -> Void
    let placeholder: String
    let selectionColor: UIColor
    let enterToSend: Bool
    let identity: ComposerInputIdentity
    let onSubmit: () -> Void
    let onLongPaste: (ComposerLongPasteRequest) -> Void

    var onPasteImages: (([NSItemProvider]) -> Void)? = nil
    var editorFont: UIFont = .systemFont(ofSize: 17)
    var onMeasuredHeight: (CGFloat) -> Void = { _ in }
    var currentText: (() -> String)? = nil
    var sendSource: ComposerSendSource? = nil
    var onLegacyPressChange: ((Bool) -> Void)? = nil

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeUIView(context: Context) -> ComposerInputTextView {
        let view = ComposerInputTextView(identity: identity)
        view.delegate = context.coordinator
        view.pasteDelegate = context.coordinator
        if #unavailable(iOS 18.0) {
            let contact = LegacyEditorContactObserver(target: nil, action: nil)
            contact.cancelsTouchesInView = false
            contact.delaysTouchesBegan = false
            contact.delaysTouchesEnded = false
            contact.onChange = { [weak coordinator = context.coordinator] pressed in
                coordinator?.parent.onLegacyPressChange?(pressed)
            }
            view.addGestureRecognizer(contact)
        }
        view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        view.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
        configure(view)
        view.applyExternalText(text)
        return view
    }

    func updateUIView(_ view: ComposerInputTextView, context: Context) {
        context.coordinator.parent = self
        if view.identity != identity {
            // The caller normally replaces the host with .id(identity). Keep
            // this path safe if SwiftUI reuses it during a reconciliation.
            view.changeIdentity(to: identity)
        }
        configure(view)
        // A local height-state update can run before SwiftUI refreshes the
        // Binding's cached value. Read the owning draft directly when supplied,
        // so layout never writes an older snapshot over a just-typed character.
        if !view.isApplyingNativeEdit, view.markedTextRange == nil {
            let current = currentText?() ?? text
            if !ComposerPastePolicy.identicalText(view.text ?? "", current) {
                view.applyExternalText(current)
            }
        }
    }

    func sizeThatFits(
        _ proposal: ProposedViewSize, uiView: ComposerInputTextView, context: Context
    ) -> CGSize? {
        guard let width = proposal.width, width > 0 else { return nil }
        // A hosting view may probe several widths in one pass. Measuring the
        // active UITextView at a trial width can change its scrollable extent.
        // Real width changes are measured again in layoutSubviews.
        let liveWidth = uiView.bounds.width
        let height = uiView.composerSize(fitting: liveWidth > 0 ? liveWidth : width).height
        return CGSize(width: width, height: height)
    }

    static func dismantleUIView(_ view: ComposerInputTextView, coordinator: Coordinator) {
        view.retire()
        view.delegate = nil
        view.pasteDelegate = nil
    }

    private func configure(_ view: ComposerInputTextView) {
        view.applyEditorFont(editorFont)
        view.placeholder = placeholder
        view.tintColor = selectionColor
        let returnKey: UIReturnKeyType = enterToSend ? .send : .default
        if view.returnKeyType != returnKey { view.returnKeyType = returnKey }
        sendSource?.input = view
        view.onMeasuredHeight = onMeasuredHeight
        view.onLongPaste = onLongPaste
        view.onPasteImages = onPasteImages
    }

    final class Coordinator: NSObject, UITextViewDelegate, UITextPasteDelegate {
        var parent: ComposerNativeTextInput

        init(parent: ComposerNativeTextInput) {
            self.parent = parent
        }

        func textViewDidChange(_ textView: UITextView) {
            guard let view = textView as? ComposerInputTextView, !view.isRetired else { return }
            view.observeNativeTextChange()
            let value = view.text ?? ""
            if !ComposerPastePolicy.identicalText(parent.text, value) { parent.text = value }
            // Publish the draft before any layout callback can reconcile the
            // editor. Otherwise a synchronous parent update can restore the
            // previous binding over the edit that just arrived from UIKit.
            view.publishEditingHeight()
        }

        func textViewDidBeginEditing(_ textView: UITextView) {
            guard let view = textView as? ComposerInputTextView, !view.isRetired else { return }
            parent.onFocusChange(true)
        }

        func textViewDidEndEditing(_ textView: UITextView) {
            guard let view = textView as? ComposerInputTextView, !view.isRetired else { return }
            parent.onFocusChange(false)
        }

        func textView(
            _ textView: UITextView, shouldChangeTextIn range: NSRange, replacementText text: String
        ) -> Bool {
            guard let view = textView as? ComposerInputTextView, !view.isRetired else { return false }
            if ComposerPastePolicy.shouldSubmitReturn(
                replacement: text, enterToSend: parent.enterToSend,
                isPasting: view.isInsertingPaste,
                isComposing: view.markedTextRange != nil || view.isHandlingCompositionCommit
            ) {
                parent.onSubmit()
                return false
            }
            return true
        }

        func textPasteConfigurationSupporting(
            _ textPasteConfigurationSupporting: any UITextPasteConfigurationSupporting,
            performPasteOf attributedString: NSAttributedString, to textRange: UITextRange
        ) -> UITextRange {
            guard let view = textPasteConfigurationSupporting as? ComposerInputTextView,
                  !view.isRetired else { return textRange }
            // UIKit still loads and combines short/multiple/rich paste items.
            // A dedicated insertion path identifies even asynchronous newline
            // pastes, which must never trigger the Return-to-send delegate.
            return view.insertSystemPaste(attributedString.string, into: textRange) ?? textRange
        }
    }
}


@MainActor
final class ComposerInputTextView: UITextView {
    private(set) var identity: ComposerInputIdentity
    private(set) var isRetired = false
    private(set) var isInsertingPaste = false
    private(set) var isHandlingCompositionCommit = false
    private var nativeEditDepth = 0
    var isApplyingNativeEdit: Bool { nativeEditDepth > 0 || isInsertingPaste }
    var onLongPaste: ((ComposerLongPasteRequest) -> Void)?
    var onPasteImages: (([NSItemProvider]) -> Void)?
    var onMeasuredHeight: ((CGFloat) -> Void)?
    private var lastMeasuredWidth: CGFloat = 0
    private var lastMeasuredHeight: CGFloat?
    private var pendingHeightMeasurement: CGSize?
    private var heightPublicationRevision = 0
    private var editingHeightPublicationScheduled = false
    private(set) var isPublishingEditedHeight = false
    private var isUpdatingUnchangedMarkedText = false
    private var keyboardTransitionDeadline: TimeInterval = 0
    private var keyboardScreenFrame: CGRect?
    /// Reuse the existing keyboard deadline. A focused or dismissing editor
    /// keeps the established send entrance; only a settled, unfocused editor
    /// supplies the new composer origin. No extra keyboard observer is needed.
    fileprivate var permitsSendOriginSnapshot: Bool {
        !isRetired && !isFirstResponder && CACurrentMediaTime() >= keyboardTransitionDeadline
    }
    var placeholder = "" {
        didSet {
            if placeholder != oldValue { updatePlaceholder() }
        }
    }

    private let placeholderLabel = UILabel()
    private var pendingEditorFont: UIFont?
    private var cachedNaturalSize: CGSize?
    private struct HeightEnvironment: Equatable {
        let width: CGFloat
        let windowBounds: CGRect
        let safeAreaInsets: UIEdgeInsets
        let keyboardFrame: CGRect
    }
    private var lastHeightCheck: (environment: HeightEnvironment, height: CGFloat)?
    #if COMPOSER_INPUT_MEASUREMENT_PROBE
    private(set) var composerSizeRequests = 0
    private(set) var textMeasurementCount = 0
    #endif
    private var revision: UInt64 = 0
    private var observedText = ""
    private var pendingRequest: ComposerLongPasteRequest?

    init(identity: ComposerInputIdentity) {
        self.identity = identity
        super.init(frame: .zero, textContainer: nil)
        backgroundColor = .clear
        font = .systemFont(ofSize: 17)
        textColor = .label
        textContainerInset = .zero
        textContainer.lineFragmentPadding = 0
        isScrollEnabled = true
        alwaysBounceVertical = false
        showsVerticalScrollIndicator = true
        autocapitalizationType = .sentences
        autocorrectionType = .default
        allowsEditingTextAttributes = false
        placeholderLabel.font = font
        placeholderLabel.textColor = .placeholderText
        placeholderLabel.isAccessibilityElement = false
        placeholderLabel.isUserInteractionEnabled = false
        placeholderLabel.lineBreakMode = .byTruncatingTail
        addSubview(placeholderLabel)
        NotificationCenter.default.addObserver(
            self, selector: #selector(keyboardWillChangeFrame(_:)),
            name: UIResponder.keyboardWillChangeFrameNotification, object: nil
        )
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func applyEditorFont(_ newFont: UIFont) {
        pendingEditorFont = font == newFont ? nil : newFont
        applyPendingEditorFont()
    }

    private func applyPendingEditorFont() {
        // Preserve the input method's marked text until its native edit ends.
        guard let newFont = pendingEditorFont, markedTextRange == nil,
              !isApplyingNativeEdit, !isRetired else { return }
        pendingEditorFont = nil
        invalidateTextMeasurement()
        font = newFont
        typingAttributes[.font] = newFont
        placeholderLabel.font = newFont
        invalidateIntrinsicContentSize()
        setNeedsLayout()
        publishMeasuredHeight(deferred: true)
    }

    override func caretRect(for position: UITextPosition) -> CGRect {
        var rect = super.caretRect(for: position)
        // A combining mark earlier on the line can make TextKit report the
        // leading edge just before Pinyin's trailing separator. Keep the IME's
        // text and selection intact and use its adjacent, same-line endpoint.
        guard abs(rect.minX) <= 0.5, rect.height > 0, let marked = markedTextRange,
              let selection = selectedTextRange, selection.isEmpty,
              compare(position, to: selection.end) == .orderedSame,
              compare(position, to: marked.start) == .orderedDescending,
              offset(from: position, to: marked.end) == 1,
              compare(marked.end, to: endOfDocument) == .orderedSame,
              baseWritingDirection(for: position, in: .backward) != .rightToLeft,
              let suffix = textRange(from: position, to: marked.end),
              text(in: suffix) == "\u{2006}", let font else { return rect }
        let end = super.caretRect(for: marked.end)
        let x = end.minX - ("\u{2006}" as NSString).size(withAttributes: [.font: font]).width
        if abs(end.minY - rect.minY) < 1, x > 1, x < bounds.width {
            let scale = max(1, traitCollection.displayScale)
            rect.origin.x = (x * scale).rounded() / scale
        }
        return rect
    }

    override var frame: CGRect {
        didSet {
            // Growing the editor can start a second reveal after UIKit has
            // already placed the end of a multi-line insertion at the bottom.
            guard oldValue.height > 0, bounds.height > oldValue.height,
                  oldValue.width == bounds.width, contentSize.height > bounds.height,
                  abs(bounds.maxY - contentSize.height) < 1, isFirstResponder,
                  !isTracking, !isDragging, !isDecelerating, markedTextRange == nil,
                  selectedRange.location == textStorage.length else { return }
            if #available(iOS 17.4, *) {
                stopScrollingAndZooming()
            } else {
                setContentOffset(contentOffset, animated: false)
            }
        }

        willSet {
            guard newValue.width != bounds.width, bounds.width > 0, newValue.width > 0,
                  !isFirstResponder, hasText else { return }
            // On a real resize, let UIKit reflow the reading position before
            // committing the new frame. Reuse this measurement in layout.
            _ = composerSize(fitting: newValue.width)
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        placeholderLabel.frame = CGRect(x: 0, y: 0, width: bounds.width, height: font?.lineHeight ?? 21)
        if !editingHeightPublicationScheduled, needsHeightCheck {
            publishMeasuredHeight(deferred: true)
        }
    }

    @objc private func keyboardWillChangeFrame(_ notification: Notification) {
        let duration = (notification.userInfo?[UIResponder.keyboardAnimationDurationUserInfoKey] as? NSNumber)?.doubleValue ?? 0.25
        keyboardTransitionDeadline = CACurrentMediaTime() + max(0, duration)
        keyboardScreenFrame = (notification.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? NSValue)?.cgRectValue
        invalidateIntrinsicContentSize()
        setNeedsLayout()
    }

    func publishEditingHeight() {
        guard onMeasuredHeight != nil else { return }
        // Publish after UIKit finishes the edit, then update the editor and
        // transcript geometry together without scheduling animation frames.
        heightPublicationRevision += 1
        pendingHeightMeasurement = nil
        guard !editingHeightPublicationScheduled else { return }
        editingHeightPublicationScheduled = true
        if nativeEditDepth > 0 { return }
        DispatchQueue.main.async { [weak self] in
            self?.finishEditingHeightPublication()
        }
    }

    private func finishEditingHeightPublication() {
        guard editingHeightPublicationScheduled, !isRetired else { return }
        editingHeightPublicationScheduled = false
        publishMeasuredHeight(deferred: false)
    }

    private func publishMeasuredHeight(deferred: Bool) {
        guard onMeasuredHeight != nil, !isRetired, bounds.width > 0,
              let environment = heightEnvironment(width: bounds.width),
              needsHeightCheck(in: environment) else { return }
        let width = bounds.width
        let measured = composerSize(fitting: width, environment: environment).height
        lastHeightCheck = (environment, measured)
        let sameWidth = abs(lastMeasuredWidth - width) <= 0.5
        guard !sameWidth || lastMeasuredHeight != measured else {
            if pendingHeightMeasurement != nil {
                heightPublicationRevision += 1
                pendingHeightMeasurement = nil
            }
            return
        }
        let measurement = CGSize(width: width, height: measured)
        if deferred, pendingHeightMeasurement == measurement { return }
        pendingHeightMeasurement = measurement
        heightPublicationRevision += 1
        let revision = heightPublicationRevision
        let publish: @MainActor @Sendable () -> Void = { [weak self] in
            guard let self, !self.isRetired, self.heightPublicationRevision == revision else { return }
            self.pendingHeightMeasurement = nil
            self.lastMeasuredWidth = width
            self.lastMeasuredHeight = measured
            self.isPublishingEditedHeight = !deferred
            defer { self.isPublishingEditedHeight = false }
            self.onMeasuredHeight?(measured)
        }
        // Layout/external draft reconciliation must not write SwiftUI state
        // during a view update. A newer real edit supersedes this publication.
        if deferred { DispatchQueue.main.async(execute: publish) } else { publish() }
    }

    // UIKit remembers the scrolled text position and restores it whenever the
    // content grows. Deleting an overflow line clamps the offset inside
    // setContentSize without updating that memory, so the next new line jumps
    // back to the stale position and skips UIKit's own caret-reveal slide.
    private var contentSizeUpdateDepth = 0
    private var pendingScrollClamp: (contentHeight: CGFloat, offsetY: CGFloat, previousOffsetY: CGFloat)?
    private var scrollPositionRefreshScheduled = false

    override var contentSize: CGSize {
        willSet { contentSizeUpdateDepth += 1 }
        didSet {
            contentSizeUpdateDepth -= 1
            guard contentSizeUpdateDepth == 0, pendingScrollClamp != nil else { return }
            scheduleScrollPositionRefresh()
        }
    }

    override var contentOffset: CGPoint {
        didSet {
            if abs(contentOffset.y - oldValue.y) > 0.5, layer.animation(forKey: "composer.wrap") != nil {
                layer.removeAnimation(forKey: "composer.wrap")
            }
            if contentSizeUpdateDepth > 0, contentOffset.y < oldValue.y - 0.5 {
                pendingScrollClamp = (contentSize.height, contentOffset.y, oldValue.y)
            }
        }
    }

    private func scheduleScrollPositionRefresh() {
        guard !scrollPositionRefreshScheduled else { return }
        scrollPositionRefreshScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.scrollPositionRefreshScheduled = false
            guard let clamp = self.pendingScrollClamp else { return }
            self.pendingScrollClamp = nil
            guard !self.isRetired, self.window != nil,
                  !self.isTracking, !self.isDragging, !self.isDecelerating else { return }
            let offset = self.contentOffset
            let clampStillApplies = self.contentSize.height <= clamp.contentHeight + 0.5
                && abs(offset.y - clamp.offsetY) <= 0.5
            // Removing marked text from a wrapped paragraph can reflow it twice.
            // After a real line deletion the final bottom is still above the old
            // scroll position. A caret partway through revealing a new line is
            // short of that bottom and must keep its native animation.
            let insets = self.adjustedContentInset
            let bottom = max(-insets.top, self.contentSize.height - self.bounds.height + insets.bottom)
            let settledAtLowerOffset = bottom < clamp.previousOffsetY - 0.5
                && abs(offset.y - bottom) <= 0.5
            guard clampStillApplies || settledAtLowerOffset else { return }
            // Only large drafts need a full pass to prevent a late estimate
            // beyond the last line. Use the storage length as a cheap upper
            // bound on character count, without scanning text on backspace.
            if offset.y > 0, abs(offset.y - bottom) < 1,
               self.textStorage.length >= ComposerPastePolicy.longPasteCharacterThreshold,
               self.selectedRange.location == self.textStorage.length,
               let layout = self.textLayoutManager {
                layout.ensureLayout(for: layout.documentRange)
            }
            // The public setter records the position. Both assignments land
            // in the same turn, so the half-point step is never rendered.
            UIView.performWithoutAnimation {
                self.setContentOffset(CGPoint(x: offset.x, y: offset.y + 0.5), animated: false)
                self.setContentOffset(offset, animated: false)
            }
        }
    }

    override var intrinsicContentSize: CGSize {
        guard bounds.width > 0 else {
            return CGSize(width: UIView.noIntrinsicMetric, height: ceil(font?.lineHeight ?? 21))
        }
        return CGSize(width: UIView.noIntrinsicMetric, height: composerSize(fitting: bounds.width).height)
    }

    private func invalidateTextMeasurement() {
        cachedNaturalSize = nil
        lastHeightCheck = nil
    }

    private func heightEnvironment(width: CGFloat) -> HeightEnvironment? {
        guard let window else { return nil }
        return HeightEnvironment(width: width, windowBounds: window.bounds,
            safeAreaInsets: window.safeAreaInsets,
            keyboardFrame: keyboardScreenFrame.map { window.convert($0, from: nil) }
                ?? window.keyboardLayoutGuide.layoutFrame)
    }

    private var needsHeightCheck: Bool {
        guard let environment = heightEnvironment(width: bounds.width) else { return true }
        return needsHeightCheck(in: environment)
    }

    private func needsHeightCheck(in environment: HeightEnvironment) -> Bool {
        guard let checked = lastHeightCheck,
              checked.height == lastMeasuredHeight else { return true }
        // A height animation changes only this view's bounds.height. Recheck
        // text/font edits, width, safe area, window or keyboard budget changes.
        return checked.environment != environment
    }

    func composerSize(fitting width: CGFloat) -> CGSize {
        composerSize(fitting: width, environment: heightEnvironment(width: width))
    }

    private func composerSize(fitting width: CGFloat, environment: HeightEnvironment?) -> CGSize {
        #if COMPOSER_INPUT_MEASUREMENT_PROBE
        composerSizeRequests += 1
        #endif
        let lineHeight = font?.lineHeight ?? 21
        var heightBudget = lineHeight * 5
        let natural: CGFloat
        if let cachedNaturalSize, cachedNaturalSize.width == width {
            natural = cachedNaturalSize.height
        } else {
            if bounds.width == width, let layout = textLayoutManager, textContainer.size.width == width {
                // Ask TextKit for only the fragments needed to reach the height cap.
                // Include the empty final line when the draft ends in a newline.
                var measuredHeight: CGFloat = 0
                layout.enumerateTextLayoutFragments(from: nil, options: [.ensuresLayout, .ensuresExtraLineFragment]) { fragment in
                    measuredHeight = fragment.layoutFragmentFrame.maxY
                    return measuredHeight < heightBudget
                }
                natural = measuredHeight
            } else {
                natural = super.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude)).height
            }
            cachedNaturalSize = CGSize(width: width, height: natural)
            #if COMPOSER_INPUT_MEASUREMENT_PROBE
            textMeasurementCount += 1
            #endif
        }
        // Grow naturally up to five lines, while leaving room for the chat
        // above the keyboard. Round the available budget down to whole lines.
        if let environment {
            var bottom = environment.windowBounds.maxY - environment.safeAreaInsets.bottom
            // A freshly-created editor may join an already-open keyboard.
            let keyboard = environment.keyboardFrame
            let overlap = environment.windowBounds.intersection(keyboard)
            if !overlap.isNull, overlap.width >= environment.windowBounds.width * 0.75,
               keyboard.maxY >= environment.windowBounds.maxY - 1 {
                bottom = min(bottom, keyboard.minY)
            }
            let available = max(lineHeight, bottom - environment.windowBounds.minY - environment.safeAreaInsets.top)
            heightBudget = min(heightBudget, available * 0.4)
        }
        let maximumHeight = max(lineHeight, floor((heightBudget + 0.01) / lineHeight) * lineHeight)
        return CGSize(width: width, height: ceil(min(max(natural, lineHeight), maximumHeight)))
    }

    private func revealWrappedComposition(from start: CGFloat, previousHeight: CGFloat) {
        let end = contentSize.height - bounds.height + adjustedContentInset.bottom
        let delta = end - start
        // Only reveal a new last line once the editor has stopped growing.
        guard let lastMeasuredHeight, abs(lastMeasuredHeight - bounds.height) <= 0.5,
              isFirstResponder, !isRetired, !isInsertingPaste,
              !isTracking, !isDragging, !isDecelerating,
              !UIAccessibility.isReduceMotionEnabled,
              selectedRange.length == 0, selectedRange.location == textStorage.length,
              abs(previousHeight - bounds.height + adjustedContentInset.bottom - start) < 1,
              let font, abs(delta - font.lineHeight) < 1.5 else { return }
        // Preserve the native edit. Give the single-line reveal to the layer
        // so the marked-text candidate refresh cannot skip its middle frames.
        let motion = CABasicAnimation(keyPath: "bounds.origin.y")
        motion.fromValue = start
        motion.toValue = end
        motion.duration = 0.105
        motion.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        setContentOffset(CGPoint(x: contentOffset.x, y: end), animated: false)
        layer.add(motion, forKey: "composer.wrap")
    }

    private func performNativeEdit(inserting replacement: String = "", _ edit: () -> Void) {
        let previousHeight = contentSize.height
        let previousY = contentOffset.y
        let previousRevision = revision
        nativeEditDepth += 1
        defer {
            nativeEditDepth -= 1
            if nativeEditDepth == 0 {
                if !isUpdatingUnchangedMarkedText || revision != previousRevision {
                    invalidateTextMeasurement()
                }
                applyPendingEditorFont()
                finishEditingHeightPublication()
                if revision != previousRevision, markedTextRange != nil {
                    revealWrappedComposition(from: previousY, previousHeight: previousHeight)
                }
            }
        }

        guard nativeEditDepth == 1, replacement.utf16.count > 1,
              replacement.contains(where: \.isNewline) else {
            edit()
            return
        }
        // A multi-paragraph paste can start a scroll toward an estimated
        // endpoint. Resolve it once, leaving ordinary typing and Return alone.
        UIView.performWithoutAnimation(edit)
        guard contentSize.height > bounds.height, let layout = textLayoutManager else { return }
        layout.ensureLayout(for: layout.documentRange)
        setNeedsLayout()
        layoutIfNeeded()
        // Let UIKit reveal the insertion only if the final line still falls below the viewport.
        if contentSize.height > bounds.maxY + 1, isFirstResponder,
           !isTracking, !isDragging, !isDecelerating,
           selectedRange.length == 0, selectedRange.location == textStorage.length {
            scrollRangeToVisible(selectedRange)
        }
    }

    override func insertText(_ text: String) {
        let previous = isHandlingCompositionCommit
        isHandlingCompositionCommit = previous || markedTextRange != nil
        defer { isHandlingCompositionCommit = previous }
        performNativeEdit(inserting: text) { super.insertText(text) }
    }

    // Geometry updates may synchronously ask SwiftUI to update this editor
    // between UIKit changing text and delivering didChange. Native input owns
    // that interval; a binding snapshot must never restore text or selection.
    override func deleteBackward() {
        performNativeEdit { super.deleteBackward() }
    }

    override func setMarkedText(_ markedText: String?, selectedRange: NSRange) {
        let previous = isUpdatingUnchangedMarkedText
        let snapshot: NSAttributedString? = markedText.flatMap { value in
            guard !value.isEmpty, let range = markedTextRange,
                  value.utf16.count == offset(from: range.start, to: range.end),
                  ComposerPastePolicy.identicalText(text(in: range) ?? "", value) else { return nil }
            return textStorage.attributedSubstring(from: NSRange(
                location: offset(from: beginningOfDocument, to: range.start),
                length: offset(from: range.start, to: range.end)))
        }
        isUpdatingUnchangedMarkedText = snapshot != nil
        defer { isUpdatingUnchangedMarkedText = previous }
        performNativeEdit {
            super.setMarkedText(markedText, selectedRange: selectedRange)
            // Keep native selection/styling work. Reuse sizing only when the
            // same marked substring also retains every attributed-text value.
            // A font/paragraph/style change must still invalidate measurement.
            if let snapshot {
                let current = markedTextRange.map { range in
                    textStorage.attributedSubstring(from: NSRange(
                        location: offset(from: beginningOfDocument, to: range.start),
                        length: offset(from: range.start, to: range.end)))
                }
                isUpdatingUnchangedMarkedText = current.map { snapshot.isEqual(to: $0) } ?? false
                if !isUpdatingUnchangedMarkedText { invalidateIntrinsicContentSize() }
            }
        }
    }

    // The Chinese keyboard can use attributed marked text instead of the
    // string entry point. Native input owns this entire edit, including UIKit
    // callbacks that may synchronously reconcile the surrounding SwiftUI view.
    override func setAttributedMarkedText(_ markedText: NSAttributedString?, selectedRange: NSRange) {
        performNativeEdit { super.setAttributedMarkedText(markedText, selectedRange: selectedRange) }
    }

    override func unmarkText() {
        performNativeEdit { super.unmarkText() }
    }

    override func replace(_ range: UITextRange, withText text: String) {
        performNativeEdit(inserting: text) { super.replace(range, withText: text) }
    }

    override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
        if action == #selector(UIResponderStandardEditActions.paste(_:)),
           isEditable, !isRetired, pendingRequest == nil, onPasteImages != nil,
           UIPasteboard.general.hasImages { return true }
        return super.canPerformAction(action, withSender: sender)
    }

    override func paste(_ sender: Any?) {
        guard !isRetired, pendingRequest == nil else { return }
        let board = UIPasteboard.general
        // Fetch providers only for an explicit paste. One image may advertise
        // several formats; reserve one attachment slot per item, in order.
        if board.hasImages, let onPasteImages {
            let providers = board.itemProviders
            let images = providers.filter { $0.hasItemConformingToTypeIdentifier(UTType.image.identifier) }
            if !images.isEmpty {
                let strings = board.hasStrings ? (board.strings ?? []) : []
                if markedTextRange != nil { unmarkText() }
                onPasteImages(images)
                let caption = strings.filter { !$0.isEmpty && $0 != "\u{FFFC}" }.joined(separator: "\n")
                if !caption.isEmpty { insertPastedText(caption) }
                return
            }
        }
        // A single textual representation is captured exactly once. If UIKit
        // needs to combine items or decode rich-only content, leave that work
        // to its ordinary paste pipeline rather than dropping unknown payloads.
        if board.numberOfItems == 1, let pastedText = board.string,
           ComposerPastePolicy.shouldOfferAttachment(for: pastedText), let onLongPaste {
            if markedTextRange != nil { unmarkText() }
            observeNativeTextChange()
            let snapshot = ComposerPasteSnapshot(
                token: UUID(), identity: identity, revision: revision,
                originalText: text ?? "", selection: selectedRange, pastedText: pastedText
            )
            let request = ComposerLongPasteRequest(host: self, snapshot: snapshot)
            pendingRequest = request
            onLongPaste(request)
            return
        }
        // Also covers the synchronous path on OS versions that insert before
        // invoking the paste delegate. The delegate covers async providers.
        isInsertingPaste = true
        defer { isInsertingPaste = false }
        super.paste(sender)
    }

    fileprivate func canResolve(_ request: ComposerLongPasteRequest) -> Bool {
        !isRetired && request.snapshot.matches(
            token: pendingRequest?.id, identity: identity, revision: revision, text: text ?? "",
            selection: selectedRange
        )
    }

    fileprivate func resolve(_ request: ComposerLongPasteRequest, insertText: Bool) -> Bool {
        guard canResolve(request) else { return false }
        pendingRequest = nil
        if insertText {
            insertPastedText(request.text)
            restoreFocusIfNeeded(request)
        }
        return true
    }

    fileprivate func cancel(_ request: ComposerLongPasteRequest) {
        guard pendingRequest?.id == request.id else { return }
        pendingRequest = nil
    }

    fileprivate func insertSystemPaste(_ string: String, into range: UITextRange) -> UITextRange? {
        guard !isRetired, pendingRequest == nil else { return nil }
        let startOffset = offset(from: beginningOfDocument, to: range.start)
        selectedTextRange = range
        insertPastedText(string)
        guard let start = position(from: beginningOfDocument, offset: startOffset),
              let end = position(from: start, offset: string.utf16.count) else { return nil }
        return textRange(from: start, to: end)
    }

    private func insertPastedText(_ string: String) {
        let previous = isInsertingPaste
        isInsertingPaste = true
        defer { isInsertingPaste = previous }
        let manager = undoManager
        manager?.beginUndoGrouping()
        // Native insertText replaces the selected range and owns the undo edit;
        // assigning .text here would lose the native selection/undo operation.
        performNativeEdit(inserting: string) { super.insertText(string) }
        manager?.endUndoGrouping()
        manager?.setActionName("粘贴")
        observeNativeTextChange()
        // UIKit may already have delivered this delegate; equality checks make
        // this explicit publication idempotent for programmatic insertions.
        delegate?.textViewDidChange?(self)
    }

    func observeNativeTextChange() {
        let current = text ?? ""
        let changed = !ComposerPastePolicy.identicalText(observedText, current)
        if changed {
            invalidateTextMeasurement()
            revision &+= 1
            observedText = current
            pendingRequest = nil
        }
        updatePlaceholder()
        if changed || !isUpdatingUnchangedMarkedText { invalidateIntrinsicContentSize() }
    }

    func applyExternalText(_ value: String) {
        guard !isRetired, !isApplyingNativeEdit, markedTextRange == nil else { return }
        let oldSelection = selectedRange
        text = value
        let length = value.utf16.count
        let location = min(oldSelection.location, length)
        selectedRange = NSRange(location: location, length: min(oldSelection.length, length - location))
        observeNativeTextChange()
        publishMeasuredHeight(deferred: true)
    }

    func changeIdentity(to identity: ComposerInputIdentity) {
        pendingRequest = nil
        revision &+= 1
        let previousDelegate = delegate
        delegate = nil
        if markedTextRange != nil { unmarkText() }
        text = ""
        observedText = ""
        delegate = previousDelegate
        self.identity = identity
        pendingScrollClamp = nil
        invalidateTextMeasurement()
        lastMeasuredHeight = nil
        pendingHeightMeasurement = nil
        lastMeasuredWidth = 0
        heightPublicationRevision += 1
        undoManager?.removeAllActions()
    }

    func retire() {
        isRetired = true
        NotificationCenter.default.removeObserver(self)
        heightPublicationRevision += 1
        onMeasuredHeight = nil
        pendingRequest = nil
        onLongPaste = nil
        onPasteImages = nil
        undoManager?.removeAllActions()
    }

    private func updatePlaceholder() {
        if placeholderLabel.text != placeholder {
            placeholderLabel.text = placeholder
            accessibilityLabel = placeholder
        }
        placeholderLabel.isHidden = hasText
    }

    private func restoreFocusIfNeeded(_ request: ComposerLongPasteRequest) {
        guard request.shouldRestoreFocus else { return }
        let expectedIdentity = request.identity
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.isRetired, self.identity == expectedIdentity, self.window != nil else { return }
            self.becomeFirstResponder()
        }
    }
}
#endif

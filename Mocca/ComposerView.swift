import SwiftUI
import UIKit

/// Read only while the drawer is deciding whether to claim a drag. The native
/// editor keeps its selection gestures, without publishing selection changes
/// through the chat or depending on UIKit's private handle view classes.
@MainActor
enum ComposerTextSelectionInteractionGate {
    private static weak var focusedResponder: UIResponder?

    /// Capture only our concrete editor. Keyboard animation readers must not
    /// inherit the curve of a search field or a text field in a sheet.
    static var focusedComposerInput: ComposerInputTextView? {
        focusedResponder = nil
        defer { focusedResponder = nil }
        UIApplication.shared.sendAction(
            #selector(UIResponder.moccaCaptureComposerSelectionResponder(_:)),
            to: nil, from: nil, for: nil
        )
        guard let input = focusedResponder as? ComposerInputTextView,
              input.isFirstResponder, input.window != nil else { return nil }
        return input
    }

    static var ownsCurrentTouch: Bool {
        focusedResponder = nil
        defer { focusedResponder = nil }
        UIApplication.shared.sendAction(
            #selector(UIResponder.moccaCaptureComposerSelectionResponder(_:)),
            to: nil, from: nil, for: nil
        )
        guard let view = focusedResponder as? UIView,
              view.isFirstResponder, view.window != nil,
              let input = view as? any UITextInput,
              let range = input.selectedTextRange else { return false }

        let geometryView = input.textInputView ?? view
        let rects = (input.selectionRects(for: range).map(\.rect) + [
            input.caretRect(for: range.start),
            input.caretRect(for: range.end)
        ]).filter { !$0.isNull && !$0.isInfinite && !$0.isEmpty }
            .map { $0.insetBy(dx: -24, dy: -24) }
        guard !rects.isEmpty else { return false }

        // Include ancestors because SwiftUI's drawer gesture lives above the
        // editable field, and selection handles can extend beyond its bounds.
        var ancestor: UIView? = geometryView
        while let current = ancestor {
            for recognizer in current.gestureRecognizers ?? [] {
                guard recognizer.isEnabled, recognizer.numberOfTouches > 0 else {
                    continue
                }
                switch recognizer.state {
                case .possible, .began, .changed:
                    break
                default:
                    continue
                }
                for index in 0..<recognizer.numberOfTouches {
                    let point = recognizer.location(ofTouch: index, in: geometryView)
                    if rects.contains(where: { $0.contains(point) }) { return true }
                }
            }
            ancestor = current.superview
        }
        return false
    }

    fileprivate static func capture(_ responder: UIResponder) {
        focusedResponder = responder
    }
}

private extension UIResponder {
    @objc func moccaCaptureComposerSelectionResponder(_ sender: Any?) {
        ComposerTextSelectionInteractionGate.capture(self)
    }
}

/// Read the observable target directly, without registering an animating
/// Binding on the entire composer. Callbacks also read the live target when
/// multiple native edits arrive before SwiftUI renders another body.
struct ComposerInputHeightAccess {
    let get: () -> (identity: ComposerInputIdentity, height: CGFloat)?
    let set: ((identity: ComposerInputIdentity, height: CGFloat)?, Bool) -> Void
}

struct ComposerShellMeasurement: Equatable, Sendable {
    let height: CGFloat
    let identity: ComposerInputIdentity
    let showsAttachments: Bool

    func attachmentStripResized(from previous: Self?) -> Bool {
        guard let previous, previous.identity == identity else { return false }
        return previous.showsAttachments != showsAttachments && abs(previous.height - height) > 0.5
    }
}

extension Transaction {
    init(composerTranscriptLift lifts: Bool) {
        self.init(animation: nil)
        disablesAnimations = true
        composerTranscriptLift = lifts
    }
}

/// UIKit can retarget a finger near the end of this narrow gap to the transcript.
/// Admit the actual touch location, before the chat handles a tap-to-dismiss.
private struct ComposerKeyboardGap: UIViewRepresentable {
    final class TouchView: UIView, UIGestureRecognizerDelegate {
        private let tap = UITapGestureRecognizer()

        override func didMoveToWindow() {
            super.didMoveToWindow()
            tap.view?.removeGestureRecognizer(tap)
            guard window != nil else { return }
            var responder = next
            while let current = responder {
                if let host = current as? UIViewController {
                    tap.delegate = self
                    host.view.addGestureRecognizer(tap)
                    return
                }
                responder = current.next
            }
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            let point = touch.location(in: self)
            guard bounds.contains(point), let root = window?.rootViewController?.viewIfLoaded else { return false }
            let keyboard = root.keyboardLayoutGuide.layoutFrame
            let bottom = convert(CGPoint(x: point.x, y: bounds.maxY), to: root)
            return keyboard.minY < root.bounds.maxY - root.safeAreaInsets.bottom
                && keyboard.maxY >= root.bounds.maxY - 1
                && bottom.x >= keyboard.minX && bottom.x < keyboard.maxX
                && abs(bottom.y - keyboard.minY) <= 1
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                               shouldBeRequiredToFailBy other: UIGestureRecognizer) -> Bool {
            !(other is UIPanGestureRecognizer)
        }
    }

    func makeUIView(context: Context) -> TouchView {
        let view = TouchView()
        view.isOpaque = false
        view.isUserInteractionEnabled = false
        return view
    }

    func updateUIView(_ view: TouchView, context: Context) {}
}

/// A short refresh-rate hint for the start of a user-initiated float-up.
/// The display link never drives the animation or changes message delivery.
@MainActor
private final class ComposerSendRefresh: NSObject {
    private weak var link: CADisplayLink?
    private var deadline: CFTimeInterval = 0

    func begin(in scene: UIWindowScene?, sentAt: CFTimeInterval) {
        guard let scene, scene.activationState == .foregroundActive,
              scene.traitCollection.userInterfaceIdiom == .phone,
              scene.screen.maximumFramesPerSecond >= 120,
              !ProcessInfo.processInfo.isLowPowerModeEnabled else { return }

        // A synchronous save may have used up the whole startup window.
        let end = sentAt + 0.150
        guard CACurrentMediaTime() < end else { return }
        deadline = end
        guard link == nil else { return }
        let link = CADisplayLink(target: self, selector: #selector(tick(_:)))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 80, maximum: 120, preferred: 120)
        self.link = link
        link.add(to: .main, forMode: .common)
    }

    @objc private func tick(_ sender: CADisplayLink) {
        if CACurrentMediaTime() >= deadline { stop() }
    }

    func stop() {
        link?.invalidate()
        link = nil
    }
}

struct ComposerView: View {
    let inputHeight: ComposerInputHeightAccess
    let onEditorFocus: (ComposerInputTextView) -> Void
    var onInputHeightChange: (CGFloat) -> Void = { _ in }
    var onShellHeightChange: (CGFloat) -> Void = { _ in }
    var onMeasuredHeight: (ComposerShellMeasurement, Bool) -> Void = { _, _ in }
    @Environment(AppModel.self) private var model
    @Environment(\.colorScheme) private var colorScheme
    @State private var isFocused = false
    @GestureState private var isPressingInput = false
    @State private var pressedLegacyEditor: ComposerInputIdentity?
    @State private var isGroupReplyControlExpanded = false
    @State private var inputResetID = 0
    @State private var sendSource = ComposerSendSource()
    @State private var sendRefresh = ComposerSendRefresh()
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var longPasteRequest: ComposerLongPasteRequest?
    @State private var isLongPastePresented = false
    @State private var longPasteError: String?
    @State private var convertingPasteID: UUID?
    @State private var pasteConversionTask: Task<Void, Never>?

    private let inputFocusExpansion: CGFloat = 6
    private let bottomGap: CGFloat = 6
    private let controlVisualHeight: CGFloat = 38
    private let leadingControlsVerticalOffset: CGFloat = 3

    private var usesNativeGlass: Bool {
        if #available(iOS 26.0, *) {
            return model.preferences.useLiquidGlassComposer
        }
        return false
    }

    // Observe only focus areas so UIKit can keep handling text selection.
    private var inputPress: some Gesture {
        LongPressGesture(minimumDuration: .infinity)
            .updating($isPressingInput) { pressing, state, _ in state = pressing }
    }

    private var showsNamedModelEntry: Bool {
        model.selectedConversationIsGroupChat || model.preferences.composerModelEntryStyle == .name
    }

    private var promptPlaceholder: String {
        let custom = model.preferences.chatInputPlaceholder.trimmingCharacters(in: .whitespacesAndNewlines)
        if !custom.isEmpty { return custom }
        return model.selectedConversationIsGroupChat
            ? L10n.lookup("给群聊发消息")
            : L10n.assistantPrompt("给%@发消息", name: model.currentAssistant.name)
    }

    private var composerBackgroundOpacity: Double {
        colorScheme == .dark
            ? model.preferences.chatInputBackgroundOpacityDark
            : model.preferences.chatInputBackgroundOpacityLight
    }

    private var hasSendableDraft: Bool {
        let whitespace = CharacterSet.whitespacesAndNewlines
        return convertingPasteID == nil
            && !model.hasUnreadyImages(for: model.selectedConversationID) && (
            model.draft.unicodeScalars.contains { !whitespace.contains($0) }
            || !model.pendingAttachments.isEmpty
        )
    }

    var body: some View {
        let conversationID = model.selectedConversationID
        let inputRevision = inputResetID
        let inputIdentity = ComposerInputIdentity(conversationID: conversationID, resetRevision: inputRevision)
        let tracksPress = !usesNativeGlass || reduceMotion
        let focusPress = tracksPress ? inputPress : nil
        let showsInputPress = tracksPress && (isPressingInput || pressedLegacyEditor == inputIdentity)
        let pressScale: CGFloat = showsInputPress && !reduceMotion ? 1.018 : 1
        let pressAnimation: Animation = showsInputPress ? .easeOut(duration: 0.10) : .spring(duration: 0.22, bounce: 0.08)
        let wholeComposerScale: CGFloat = if #available(iOS 18.0, *) { pressScale } else { 1 }
        let shellShape = RoundedRectangle(cornerRadius: 30, style: .continuous)
        let editorFont = AppFontStore.uiFont(
            postScriptName: model.preferences.appFontPostScriptName,
            size: 18 * CGFloat(model.preferences.chatFontScale)
        )
        let targetHeight = inputHeight.get().flatMap { $0.identity == inputIdentity ? $0.height : nil }
        let shell = ComposerContents {
            let draftBinding = Binding(
                get: {
                    model.composerDraftText(for: conversationID)
                },
                set: { value in
                    // Ignore only callbacks from an input control that was already
                    // replaced after a successful send. During a conversation
                    // switch, the retiring field still writes to its original
                    // conversation instead of contaminating the newly selected one.
                    guard inputRevision == inputResetID else { return }
                    model.setComposerDraftText(value, for: conversationID)
                }
            )

            VStack(spacing: 8) {
                PendingAttachmentsStrip()

                let pendingCount = model.pendingUserBatch(for: conversationID).count

                if model.selectedConversationIsGroupChat,
                   let conversationID = model.selectedConversation?.id {
                    GroupReplyControl(
                        conversationID: conversationID,
                        isExpanded: $isGroupReplyControlExpanded,
                        onHeightChange: { delta in
                            guard conversationID == model.selectedConversationID else { return }
                            onShellHeightChange(delta)
                        }
                    )
                }

                let editor = ComposerNativeTextInput(
                    text: draftBinding,
                    onFocusChange: { focused in
                        guard conversationID == model.selectedConversationID,
                              inputRevision == inputResetID else { return }
                        // A rapid dismissal can leave no first responder by the time
                        // the keyboard notification reaches the outer layout.
                        if focused, usesNativeGlass, let input = sendSource.input,
                           input.identity == inputIdentity, !input.isRetired {
                            onEditorFocus(input)
                        }
                        isFocused = focused
                    },
                    placeholder: promptPlaceholder,
                    selectionColor: model.themeTextSelectionUIColor,
                    enterToSend: model.preferences.enterToSendOnMobile,
                    identity: inputIdentity,
                    onSubmit: { submitDraft(for: conversationID) },
                    onLongPaste: receiveLongPaste,
                    onPasteImages: { providers in
                        guard conversationID == model.selectedConversationID, inputRevision == inputResetID else { return }
                        model.addPastedImages(providers, for: conversationID)
                    },
                    editorFont: editorFont,
                    onMeasuredHeight: { height in
                        updateInputHeight(height, identity: inputIdentity)
                    },
                    currentText: { model.composerDraftText(for: conversationID) },
                    sendSource: sendSource,
                    onLegacyPressChange: { pressed in
                        if pressed {
                            pressedLegacyEditor = inputIdentity
                        } else if pressedLegacyEditor == inputIdentity {
                            pressedLegacyEditor = nil
                        }
                    }
                )
                    .id(inputIdentity)
                    // Shell controls may animate independently. Their geometry
                    // must not refresh UIKit text traits or marked-text layout.
                    .environment(\.composerHeightPresentation, nil)
                    .frame(height: targetHeight, alignment: .top)
                    .clipped()
                    .frame(maxWidth: .infinity, alignment: .leading)
                    // Use the shell's existing inset without changing text wrapping.
                    .offset(x: 4)
                    // Share the existing padding above and below the editor so
                    // text and caret sit lower without moving the toolbar.
                    .padding(.vertical, inputFocusExpansion / 2)

                // Extend the focus target into the existing gap above the toolbar.
                let focusPadding = Color.clear
                    .padding(.bottom, -8)
                    .contentShape(Rectangle())
                    .onTapGesture { requestInputFocus(inputIdentity) }
                if #available(iOS 18.0, *) {
                    editor.background(focusPadding).simultaneousGesture(focusPress)
                } else {
                    editor.background(focusPadding.simultaneousGesture(inputPress))
                }

                // Share one draft check across the toolbar for this render.
                let hasDraft = hasSendableDraft
                let isStop = model.showsReplyStop(in: conversationID, hasDraft: hasDraft)
                let canSend = isStop || (hasDraft && !model.isSavingDraft(in: conversationID))
                let hasSeparateStop = !isStop && model.selectedConversationIsStreaming
                let isCrowded = pendingCount > 0 && hasSeparateStop && !model.visibleQuickPhrases.isEmpty
                HStack(spacing: isCrowded ? 4 : (showsNamedModelEntry ? 6 : 10)) {
                    HStack(spacing: 4) {
                        Button {
                            presentBottomToolsAfterDismissingKeyboard()
                        } label: {
                            Image(systemName: "plus")
                                .font(.system(size: 19, weight: .medium))
                                .frame(width: controlVisualHeight, height: controlVisualHeight)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(L10n.lookup("打开工具菜单"))
                    }
                    .overlay(alignment: .top) {
                        // The strip ends at the lowered tool button's top edge.
                        Color.clear
                            .frame(height: leadingControlsVerticalOffset)
                            .contentShape(Rectangle())
                            .onTapGesture { requestInputFocus(inputIdentity) }
                            .simultaneousGesture(focusPress)
                            .accessibilityHidden(true)
                            .offset(y: -leadingControlsVerticalOffset)
                    }
                    .offset(x: -3, y: leadingControlsVerticalOffset)

                    // A batch borrows the existing focus gap. Keep the overlay out
                    // of the composer's height measurement and the editor's identity.
                    Color.clear
                        .frame(minWidth: pendingCount > 0 ? UserBatchCapsule.minimumWidth : 0, maxWidth: .infinity)
                        .frame(height: controlVisualHeight)
                        .contentShape(Rectangle())
                        .onTapGesture { requestInputFocus(inputIdentity) }
                        .simultaneousGesture(focusPress)
                        .accessibilityHidden(true)
                        .overlay(alignment: .leading) {
                            ZStack(alignment: .leading) {
                                if pendingCount > 0 {
                                    UserBatchCapsule(conversationID: conversationID, count: pendingCount)
                                        .transition(.asymmetric(insertion: .identity, removal: .opacity))
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .animation(pendingCount > 0 ? nil : .easeOut(duration: 0.12), value: pendingCount > 0)
                        }

                    if !model.visibleQuickPhrases.isEmpty {
                        Menu {
                            ForEach(model.visibleQuickPhrases) { phrase in
                                Button(phrase.title.isEmpty ? String(phrase.content.prefix(18)) : phrase.title) {
                                    model.insertQuickPhrase(phrase)
                                }
                            }
                        } label: {
                            Image(systemName: "bolt")
                                .font(.system(size: 14, weight: .medium))
                                .frame(width: 22, height: 22)
                                .background(Color.primary.opacity(0.055), in: Circle())
                                .frame(width: controlVisualHeight, height: controlVisualHeight)
                                .contentShape(Circle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(L10n.lookup("快捷短语"))
                    }

                    Button {
                        model.isModelSelectorPresented = true
                    } label: {
                        if showsNamedModelEntry {
                            ComposerModelEntryLayout(maximumWidth: 220) {
                                HStack(spacing: 5) {
                                    if model.selectedConversationIsGroupChat {
                                        Image(systemName: "person.2")
                                            .font(.system(size: 16, weight: .regular))
                                            .foregroundStyle(colorScheme == .dark ? Color.white : Color.secondary)
                                            .fixedSize()
                                            .accessibilityHidden(true)
                                    } else {
                                        ComposerModelBrandIcon(icon: model.composerModelBrandIcon)
                                            .foregroundStyle(colorScheme == .dark ? Color.white : Color.secondary)
                                            .fixedSize()
                                            .accessibilityHidden(true)
                                    }
                                    Text(model.selectedConversationIsGroupChat ? L10n.lookup("群聊成员") : model.composerModelTitle)
                                        .font(.system(size: 14, weight: .medium))
                                        .lineLimit(1)
                                        .truncationMode(.tail)
                                    Image(systemName: "chevron.down")
                                        .font(.system(size: 9, weight: .semibold))
                                        .foregroundStyle(.secondary)
                                        .fixedSize()
                                        .offset(y: 3)
                                }
                                .padding(.horizontal, 5)
                                .offset(y: 2)
                            }
                            .frame(height: controlVisualHeight)
                            .contentShape(Rectangle())
                        } else {
                            ComposerModelBubbleIcon()
                                .frame(width: 23, height: 23)
                                .scaleEffect(0.84)
                                .frame(width: controlVisualHeight, height: controlVisualHeight)
                                .contentShape(Rectangle())
                        }
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(L10n.lookup(model.selectedConversationIsGroupChat ? "群聊成员" : "选择模型"))
                    .accessibilityValue(model.selectedConversationIsGroupChat ? model.selectedConversationAssistantNames : model.composerModelTitle)
                    .accessibilityIdentifier("composer.modelSelector")
                    .layoutPriority(1)

                    if hasSeparateStop {
                        Button { model.stopStreaming() } label: {
                            Image(systemName: "stop.fill")
                                .frame(width: controlVisualHeight, height: controlVisualHeight)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(L10n.lookup("停止生成"))
                    }

                    Button {
                        guard model.selectedConversationID == conversationID else { return }
                        if isStop {
                            model.stopStreaming()
                        } else {
                            submitDraft(for: conversationID)
                        }
                    } label: {
                        Image(systemName: isStop ? "stop.fill" : "arrow.up")
                            .font(.system(size: 18, weight: .bold))
                            .foregroundStyle(canSend && colorScheme == .dark ? Color.black : Color.white)
                            .contentTransition(.identity)
                            .frame(width: controlVisualHeight, height: controlVisualHeight)
                            .background(canSend ? Color.primary : Color.secondary)
                            .clipShape(Circle())
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .disabled(!canSend)
                    .accessibilityLabel(L10n.lookup(isStop ? "停止生成" : "发送"))
                    .accessibilityIdentifier(isStop ? "composer.stop" : "composer.send")
                    .transaction { transaction in
                        transaction.disablesAnimations = true
                    }
                }
                .legacyComposerPressScale(pressScale, animation: pressAnimation)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .background {
            composerBackground(shellShape)
                .overlay {
                    if tracksPress {
                        shellShape
                            .fill(reduceMotion ? Color.primary : Color.white)
                            .opacity(showsInputPress ? (reduceMotion ? 0.06 : 0.10) : 0)
                            .animation(.easeOut(duration: 0.10), value: showsInputPress)
                            .allowsHitTesting(false)
                    }
                }
                .legacyComposerPressScale(pressScale, animation: pressAnimation)
                .contentShape(shellShape)
                .onTapGesture { requestInputFocus(inputIdentity) }
                .simultaneousGesture(focusPress)
        }

        let surface = composerSurface(shell, in: shellShape)
        // Keep selection visibility inside the moving shell. Its parent
        // must keep the same position animation as the press scale settles.
        .opacity(model.messageSelection == nil ? 1 : 0)
        .animation(pressAnimation) { shell in
            shell.scaleEffect(wholeComposerScale)
        }
        // Resolve keyboard motion once for the whole composer. A replacement
        // editor must enter at the shell's current position, not its endpoint.
        .geometryGroup()
        .padding(.bottom, bottomGap)
        .overlay(alignment: .bottom) {
            if isFocused {
                ComposerKeyboardGap()
                    .frame(height: bottomGap)
                    .accessibilityHidden(true)
            }
        }
        .padding(.horizontal, 12)

        ComposerContents {
            let showsAttachments = !model.pendingAttachmentItems.isEmpty
            surface.onGeometryChange(for: ComposerShellMeasurement.self) { proxy in
                ComposerShellMeasurement(height: proxy.size.height, identity: inputIdentity, showsAttachments: showsAttachments)
            } action: { measurement in
                guard measurement.identity.conversationID == model.selectedConversationID,
                      measurement.identity.resetRevision == inputResetID else { return }
                onMeasuredHeight(measurement, !reduceMotion)
            }
        }
        .onAppear {
            model.isComposerFocused = isFocused
        }
        .onDisappear {
            sendRefresh.stop()
            cancelLongPaste()
            if let input = sendSource.input, input.isFirstResponder { input.resignFirstResponder() }
            isFocused = false
            if model.isComposerFocused {
                model.isComposerFocused = false
            }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase != .active { sendRefresh.stop() }
        }
        .onChange(of: model.selectedConversationID) { _, _ in
            sendRefresh.stop()
            cancelLongPaste()
        }
        .onChange(of: isFocused) { _, focused in
            model.isComposerFocused = focused
        }
        .alert(L10n.lookup("粘贴的文字较长"), isPresented: $isLongPastePresented, presenting: longPasteRequest) { request in
            Button(L10n.lookup("转为 TXT 附件")) { convertLongPaste(request) }
            Button(L10n.lookup("保留文字")) {
                if canCommitLongPaste(request) {
                    _ = request.insertAsText()
                }
                cancelLongPaste()
            }
            Button(L10n.lookup("取消"), role: .cancel) { cancelLongPaste() }
        } message: { _ in
            Text(longPasteError ?? L10n.lookup("这次粘贴的文字达到 5000 个字符。要转成 TXT 附件吗？也可以继续作为消息文字粘贴。"))
        }
        .onChange(of: isLongPastePresented) { _, presented in
            if !presented, convertingPasteID == nil {
                cancelLongPaste()
            }
        }
        #if DEBUG
        .onChange(of: model.debugFocusComposerRequest) { _, _ in
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(350))
                sendSource.input?.becomeFirstResponder()
            }
        }
        #endif
    }

    @ViewBuilder
    private func composerBackground(_ shape: RoundedRectangle) -> some View {
        if usesNativeGlass {
            Color.clear
        } else {
            let opacity = composerBackgroundOpacity * (model.preferences.useLiquidGlassComposer ? 0.18 : 1)
            shape.fill(.ultraThinMaterial)
                .overlay(shape.fill(Color(uiColor: .systemBackground).opacity(opacity)))
                .overlay(shape.stroke(Color.primary.opacity(0.10), lineWidth: 0.6))
        }
    }

    @ViewBuilder
    private func composerSurface<S: View>(_ shell: S, in shape: RoundedRectangle) -> some View {
        if #available(iOS 26.0, *), usesNativeGlass {
            let tint = Color(uiColor: model.themeActionUIColor)
            ComposerGlassHost(shell: shell
                .environment(\.backgroundMaterial, nil)
                .glassEffect(.regular.tint(Color(uiColor: .systemBackground).opacity(0))
                    .interactive(!reduceMotion), in: shape)
                .glassEffectTransition(.identity)
                .compositingGroup()
                .environment(model)
                .environment(\.locale, AppLocalization.shared.locale)
                .environment(\.colorScheme, colorScheme)
                .tint(tint)
                .accentColor(tint)
                .appFontEnvironment(model.preferences.appFontPostScriptName))
        } else if model.preferences.useLiquidGlassComposer {
            shell.compositingGroup()
        } else {
            shell
        }
    }

    private func requestInputFocus(_ identity: ComposerInputIdentity) {
        guard identity.conversationID == model.selectedConversationID,
              identity.resetRevision == inputResetID,
              let input = sendSource.input, input.identity == identity,
              !input.isRetired, input.window != nil else { return }
        // Focus from the touch action, before a SwiftUI render. Deferring the
        // responder change to updateUIView can lose the keyboard animation
        // transaction when a closing keyboard is immediately reopened.
        input.becomeFirstResponder()
    }

    private func updateInputHeight(_ height: CGFloat, identity: ComposerInputIdentity) {
        guard identity.conversationID == model.selectedConversationID,
              identity.resetRevision == inputResetID else { return }
        let previous = inputHeight.get().flatMap { $0.identity == identity ? $0.height : nil }
        guard previous == nil || abs(previous! - height) > 0.5 else { return }
        let editor = sendSource.input
        let liftsTranscript = previous != nil && isFocused && !reduceMotion
            && editor?.isFirstResponder == true && editor?.identity == identity && editor?.isPublishingEditedHeight == true
        withTransaction(Transaction(composerTranscriptLift: liftsTranscript)) {
            inputHeight.set((identity, height), liftsTranscript)
            if let previous { onInputHeightChange(height - previous) }
        }
    }

    private func submitDraft(for conversationID: UUID) {
        // The next packet is editable during a write. A second Return must
        // not even commit marked text while the first send owns this turn.
        guard model.selectedConversationID == conversationID,
              !model.isSavingDraft(in: conversationID) else { return }
        guard !model.selectedConversationIsStreaming || model.canQueueUserMessages(for: conversationID) else { return }
        guard convertingPasteID == nil else { return }

        // End the Chinese IME marked-text session before the model captures and
        // clears this conversation's packet. Otherwise the retiring UIKit
        // editor can write its pre-send composition back into SwiftUI.
        UIApplication.shared.sendAction(
            #selector(UITextInput.unmarkText),
            to: nil,
            from: nil,
            for: nil
        )
        let trimmed = model.composerDraftText(for: conversationID)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty
            || !model.composerPendingAttachments(for: conversationID).isEmpty
        else { return }

        // The outgoing text and attachments belong to their own transcript
        // row. The replacement editor is free to collect the next draft.
        let origin = model.preferences.userBubbleSendAnimationEnabled
            && model.preferences.userBubbleSendAnimationStyle == .floatUp
            && !reduceMotion && model.composerPendingAttachments(for: conversationID).isEmpty
            ? sendSource.snapshot(for: ComposerInputIdentity(
                conversationID: conversationID, resetRevision: inputResetID), readsFromStart: model.preferences.readsRepliesFromStart) : nil
        let sentAt = CACurrentMediaTime()
        guard model.sendDraft(for: conversationID, origin: origin, presentWhileSaving: true) else { return }
        if !reduceMotion, let request = model.pendingUserBubbleSendAnimation,
           request.conversationID == conversationID, request.style == .floatUp {
            sendRefresh.begin(in: sendSource.input?.window?.windowScene, sentAt: sentAt)
        }
        cancelLongPaste()
        // A retired editor no longer publishes focus changes.
        isFocused = false
        UIApplication.shared.sendAction(
            #selector(UIResponder.resignFirstResponder),
            to: nil,
            from: nil,
            for: nil
        )
        // End this input's editing identity after a successful send. The new
        // control starts at one line with no stale selection, undo or paste.
        inputResetID &+= 1
    }

    private func receiveLongPaste(_ request: ComposerLongPasteRequest) {
        guard longPasteRequest == nil, convertingPasteID == nil,
              canCommitLongPaste(request) else {
            request.cancel()
            return
        }
        longPasteRequest = request
        longPasteError = nil
        isLongPastePresented = true
    }

    private func canCommitLongPaste(_ request: ComposerLongPasteRequest) -> Bool {
        request.identity.conversationID == model.selectedConversationID
            && request.identity.resetRevision == inputResetID
            && request.isValid
            && model.composerDraftText(for: request.identity.conversationID).utf16
                .elementsEqual(request.originalText.utf16)
    }

    private func convertLongPaste(_ request: ComposerLongPasteRequest) {
        guard canCommitLongPaste(request), convertingPasteID == nil else {
            cancelLongPaste()
            return
        }
        convertingPasteID = request.id
        isLongPastePresented = false
        longPasteError = nil
        pasteConversionTask = Task { @MainActor in
            do {
                let committed = try await model.addPendingPastedText(
                    request.text, for: request.identity.conversationID,
                    canCommit: {
                        convertingPasteID == request.id && canCommitLongPaste(request)
                    }
                )
                guard convertingPasteID == request.id else { return }
                if committed { _ = request.finishAsAttachment() }
                cancelLongPaste()
            } catch {
                guard convertingPasteID == request.id else { return }
                convertingPasteID = nil
                pasteConversionTask = nil
                guard canCommitLongPaste(request) else {
                    cancelLongPaste()
                    return
                }
                // The original input and immutable paste are still available.
                // The same choice lets the user retry or keep the text instead.
                longPasteError = L10n.format("TXT 保存失败：%@\n原输入未改变，可以重试或选择保留文字。", [String(describing: error.localizedDescription)])
                isLongPastePresented = true
            }
        }
    }

    private func cancelLongPaste() {
        pasteConversionTask?.cancel()
        pasteConversionTask = nil
        longPasteRequest?.cancel()
        longPasteRequest = nil
        convertingPasteID = nil
        longPasteError = nil
        isLongPastePresented = false
    }

    private func presentBottomToolsAfterDismissingKeyboard() {
        // The tools sheet does not replace the composer, so its text field can
        // otherwise remain first responder underneath the sheet. End that
        // local focus ownership before presenting without changing the draft.
        isFocused = false
        UIApplication.shared.sendAction(
            #selector(UIResponder.resignFirstResponder),
            to: nil,
            from: nil,
            for: nil
        )
        model.presentBottomTools()
    }
}

private struct ComposerModelBrandIcon: View {
    let icon: ProviderBrandIcon?

    var body: some View {
        // Keep the original star's layout footprint and vertical alignment.
        Text(verbatim: "✦")
            .font(.system(size: 18, weight: .regular))
            .opacity(icon == nil ? 1 : 0)
            .overlay {
                if let icon {
                    Image(icon.assetName)
                        .renderingMode(icon.usesTemplateRendering ? .template : .original)
                        .resizable()
                        .scaledToFit()
                        .frame(width: 17, height: 17)
                        .foregroundStyle(Color.primary)
                }
            }
    }
}

/// Only the ring samples time. The text editor never observes animation ticks.
private struct UserBatchRing: View {
    let timer: AppModel.UserBatchTimer?
    let paused: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack {
            Circle().stroke(lineWidth: 2).opacity(0.20)
            if let timer, !paused, !reduceMotion {
                // A batch can sit behind a streaming reply long after the
                // deadline. Stop drawing the countdown when it runs out.
                let start = Date()
                let ticks = Int(ceil(timer.remaining / Duration.seconds(1) * 15))
                TimelineView(.explicit((0...ticks).lazy.map { start.addingTimeInterval(Double($0) / 15) })) { _ in
                    arc(timer.fraction)
                }
            } else {
                arc(reduceMotion ? 1 : timer?.fraction ?? 1)
            }
            Image(systemName: paused ? "play.fill" : "pause.fill")
                .font(.system(size: 9, weight: .bold))
                .offset(x: paused ? 0.6 : 0)
        }
        .frame(width: 19, height: 19)
        .accessibilityHidden(true)
    }

    private func arc(_ fraction: Double) -> some View {
        Circle()
            .trim(from: 0, to: fraction)
            .stroke(style: StrokeStyle(lineWidth: 2, lineCap: .round))
            .rotationEffect(.degrees(-90))
    }
}

private struct UserBatchCapsule: View {
    // The disabled label describes the current state. Keep it readable even
    // when the standard button style would dim it a second time.
    private struct SendStyle: ButtonStyle {
        func makeBody(configuration: Configuration) -> some View {
            configuration.label.opacity(configuration.isPressed ? 0.55 : 1)
        }
    }

    static let minimumWidth: CGFloat = 52 + 1 + 44
    let conversationID: UUID
    let count: Int
    @Environment(AppModel.self) private var model
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var appeared = false

    private var accent: Color {
        if model.preferences.themePaletteID != .defaultPalette {
            return Color(uiColor: model.themeActionUIColor)
        }
        return colorScheme == .dark
            ? Color(red: 0.70, green: 0.74, blue: 0.92)
            : Color(red: 0.29, green: 0.36, blue: 0.75)
    }

    var body: some View {
        let timer = model.userBatchTimers[conversationID]
        let paused = timer?.token == nil
        let waiting = model.isConversationStreaming(conversationID)
        ViewThatFits(in: .horizontal) {
            controls(timer: timer, paused: paused, waiting: waiting, compact: false)
                .fixedSize(horizontal: true, vertical: false)
            controls(timer: timer, paused: paused, waiting: waiting, compact: true)
        }
        .buttonStyle(.plain)
        .background {
            Capsule().fill(accent.opacity(0.10)).frame(height: 34)
        }
        // The glass host can be replaced in the same transaction as the
        // keyboard resigns. Fade the whole control after it has been mounted.
        .compositingGroup()
        .scaleEffect(appeared || reduceMotion ? 1 : 0.94, anchor: .leading)
        .opacity(appeared ? 1 : 0)
        .task {
            guard !appeared else { return }
            await Task.yield()
            guard !Task.isCancelled else { return }
            withAnimation(.easeOut(duration: reduceMotion ? 0.12 : 0.20)) { appeared = true }
        }
    }

    private func controls(timer: AppModel.UserBatchTimer?, paused: Bool, waiting: Bool, compact: Bool) -> some View {
        let status = paused ? "已暂停" : (waiting ? "等待本轮回复结束" : "等待合并发送")
        let pending = count == 1 ? L10n.lookup("1 条待发送") : L10n.format("%@ 条待发送", [String(count)])
        let numberOnly = compact || AppLocalization.shared.languageCode == "en"
        return HStack(spacing: 0) {
            Button {
                guard model.selectedConversationID == conversationID else { return }
                if paused {
                    model.resumeUserBatch(for: conversationID)
                } else {
                    model.pauseUserBatch(for: conversationID, preservingTime: true)
                }
            } label: {
                HStack(spacing: compact ? 5 : 9) {
                    UserBatchRing(timer: timer, paused: paused)
                        .foregroundStyle(paused ? Color.secondary : accent)
                    Text(verbatim: numberOnly ? String(count) : L10n.format("%@ 条", [String(count)]))
                        .font(.system(size: 13, weight: .medium).monospacedDigit())
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                }
                .padding(.horizontal, compact ? 6 : 12)
                .frame(width: compact ? 52 : nil)
                .frame(minWidth: 44, minHeight: 38)
                .contentShape(Rectangle())
            }
            .disabled(paused && !model.preferences.batchUserMessages)
            .accessibilityLabel(L10n.lookup(paused ? "继续" : "暂停"))
            .accessibilityValue(Text(verbatim: pending + ", " + L10n.lookup(status)))
            .accessibilityIdentifier(paused ? "batchSend.resume" : "batchSend.pause")

            Rectangle().fill(accent.opacity(0.26)).frame(width: 1, height: 13)
            Button {
                guard model.selectedConversationID == conversationID,
                      !model.isConversationStreaming(conversationID) else { return }
                model.sendUserBatchNow(for: conversationID)
            } label: {
                Group {
                    if compact {
                        Image(systemName: waiting ? "hourglass" : "paperplane.fill")
                            .font(.system(size: 13, weight: .semibold))
                    } else {
                        Text(L10n.lookup(waiting ? "等回复" : "立即发"))
                            .font(.system(size: 13.5, weight: .semibold))
                            .lineLimit(1)
                            .padding(.horizontal, 13)
                    }
                }
                .foregroundStyle(waiting ? Color.primary.opacity(0.64) : accent)
                .frame(minWidth: 44, minHeight: 38)
                .contentShape(Rectangle())
            }
            .buttonStyle(SendStyle())
            .disabled(waiting)
            .accessibilityLabel(L10n.lookup(waiting ? "等待本轮回复结束" : "立即发送"))
            .accessibilityIdentifier("batchSend.now")
        }
    }
}

/// Cap only the model label's proposal, retaining its intrinsic width for short
/// names. The parent toolbar can still shrink it on narrow screens, and the
/// resulting bounds are also the button's hit bounds.
private struct ComposerModelEntryLayout: Layout {
    var maximumWidth: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let label = subviews.first else { return .zero }
        let width = min(maximumWidth, proposal.width ?? maximumWidth)
        return label.sizeThatFits(ProposedViewSize(width: max(0, width), height: proposal.height))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: bounds.origin, proposal: ProposedViewSize(bounds.size))
    }
}

private struct ComposerModelBubbleIcon: View {
    var body: some View {
        ZStack {
            ComposerModelBubbleOutline()
                .stroke(style: StrokeStyle(lineWidth: 1.8, lineCap: .round, lineJoin: .round))
            HStack(spacing: 4.7) {
                Capsule().frame(width: 2, height: 2.6)
                Capsule().frame(width: 2, height: 2.6)
            }
            .offset(y: -0.8)
        }
        .foregroundStyle(Color.primary)
        .accessibilityHidden(true)
    }
}

private struct ComposerModelBubbleOutline: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.move(to: CGPoint(x: 7.8, y: 20))
        path.addCurve(to: CGPoint(x: 12, y: 21), control1: CGPoint(x: 9.1, y: 20.7), control2: CGPoint(x: 10.5, y: 21))
        path.addCurve(to: CGPoint(x: 21.5, y: 11.7), control1: CGPoint(x: 17.3, y: 21), control2: CGPoint(x: 21.5, y: 16.9))
        path.addCurve(to: CGPoint(x: 12, y: 2.3), control1: CGPoint(x: 21.5, y: 6.5), control2: CGPoint(x: 17.3, y: 2.3))
        path.addCurve(to: CGPoint(x: 2.5, y: 11.7), control1: CGPoint(x: 6.7, y: 2.3), control2: CGPoint(x: 2.5, y: 6.5))
        path.addCurve(to: CGPoint(x: 3.9, y: 16.7), control1: CGPoint(x: 2.5, y: 13.5), control2: CGPoint(x: 3, y: 15.2))
        path.addLine(to: CGPoint(x: 2.8, y: 20.6))
        path.addQuadCurve(to: CGPoint(x: 3.5, y: 21.3), control: CGPoint(x: 2.5, y: 21.6))
        path.addLine(to: CGPoint(x: 7.8, y: 20))
        path.closeSubpath()
        return path.applying(CGAffineTransform(translationX: rect.minX, y: rect.minY)
            .scaledBy(x: rect.width / 24, y: rect.height / 24))
    }
}

private extension View {
    // iOS 17 can reparent the hosted UITextView when an ancestor scales, ending an edit.
    @ViewBuilder
    func legacyComposerPressScale(_ scale: CGFloat, animation: Animation) -> some View {
        if #available(iOS 18.0, *) {
            self
        } else {
            self.animation(animation) { $0.scaleEffect(scale) }
        }
    }
}

// The outer SwiftUI layout already moves with the keyboard. Keep glass
// deformation local, including when a press reverses an unfinished dismissal.
@available(iOS 26.0, *)
private struct ComposerGlassHost<Shell: View>: UIViewControllerRepresentable {
    let shell: Shell

    func makeUIViewController(context: Context) -> UIHostingController<Shell> {
        let host = UIHostingController(rootView: shell)
        host.safeAreaRegions = []
        host.view.backgroundColor = .clear
        host.sizingOptions = .intrinsicContentSize
        return host
    }

    func updateUIViewController(_ host: UIHostingController<Shell>, context: Context) {
        host.rootView = shell
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiViewController host: UIHostingController<Shell>,
                      context: Context) -> CGSize? {
        guard let width = proposal.width, width.isFinite else { return nil }
        return host.sizeThatFits(in: CGSize(width: width, height: .greatestFiniteMagnitude))
    }
}

struct GroupChatMembersView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var editingAssistant: AssistantProfile?
    let conversationID: UUID

    private var members: [AssistantProfile] {
        guard let conversation = model.conversations.first(where: { $0.id == conversationID }) else { return [] }
        return model.assistantProfiles(for: conversation)
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(members) { assistant in
                        Button {
                            editingAssistant = assistant
                        } label: {
                            memberRow(assistant)
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("groupMembers.member.\(assistant.id.uuidString)")
                    }
                } footer: {
                    Text(L10n.lookup("模型设置仅用于本群聊，不影响助手的其他聊天。"))
                }
            }
            .navigationTitle(L10n.lookup("群聊成员"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(L10n.lookup("完成")) { dismiss() }
                        .modifier(LegacyNavigationTintModifier())
                }
            }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
        .sheet(item: $editingAssistant) { assistant in
            ModelSelectorView(
                selectedSelection: model.groupChatModelSelection(for: assistant.id, conversationID: conversationID),
                inheritedChoiceTitle: L10n.lookup("跟随助手默认模型"),
                screenTitle: L10n.format("%@的模型", [assistant.name]),
                chatOnly: true,
                onSelect: { selection in
                    model.selectGroupChatModel(selection, for: assistant.id, conversationID: conversationID)
                }
            )
            .presentationDetents([.large])
        }
    }

    private func memberRow(_ assistant: AssistantProfile) -> some View {
        let context = model.modelContext(for: assistant, conversationID: conversationID)
        let configuration = context.flatMap { context in
            context.provider.models.first { $0.id == context.selection.modelID }
        }
        let target = model.selectedGroupReplyTargetID(for: conversationID)
        return HStack(spacing: 10) {
            AssistantAvatarView(profile: assistant, size: 34)
            VStack(alignment: .leading, spacing: 4) {
                Text(assistant.name)
                    .font(.system(size: 15, weight: .medium))
                    .lineLimit(1)
                Text(L10n.lookup(target == nil || target == assistant.id.uuidString ? "参与回复" : "本次不回复"))
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
            VStack(alignment: .trailing, spacing: 4) {
                Text(configuration?.composerDisplayName ?? L10n.lookup("选择模型"))
                    .font(.system(size: 14))
                    .lineLimit(1)
                if let context {
                    Text(context.provider.name)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            Image(systemName: "chevron.right")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(.tertiary)
        }
        .foregroundStyle(.primary)
        .padding(.vertical, 4)
        .contentShape(Rectangle())
    }
}

private struct GroupReplyControl: View {
    private static let spacing: CGFloat = 8
    private static let chipHeight: CGFloat = 34
    @Environment(AppModel.self) private var model
    let conversationID: UUID
    @Binding var isExpanded: Bool
    let onHeightChange: (CGFloat) -> Void

    private var members: [AssistantProfile] {
        model.selectedConversationAssistantProfiles
    }

    private var selectedTarget: AssistantProfile? {
        model.selectedGroupReplyTarget(for: conversationID)
    }

    private var rounds: Int {
        model.groupReplyRounds(for: conversationID)
    }

    private var randomFirst: Bool {
        model.isGroupRandomFirstEnabled(for: conversationID)
    }

    private var summary: String {
        let target = selectedTarget?.name ?? L10n.lookup("全员")
        let roundText = selectedTarget == nil && rounds > 0 ? L10n.format(" · %@轮", [String(describing: rounds)]) : ""
        let randomText = selectedTarget == nil && randomFirst ? L10n.lookup(" · 随机先手") : ""
        return target + roundText + randomText
    }

    var body: some View {
        VStack(spacing: Self.spacing) {
            Button {
                guard DrawerInlineActionTapGate.allowsAction else { return }
                withAnimation(.snappy(duration: 0.22)) {
                    isExpanded.toggle()
                    // These are the same fixed dimensions used by the chip row.
                    // Publish its target in this transaction, before layout, so
                    // the transcript shares the existing expansion animation.
                    onHeightChange((isExpanded ? 1 : -1) * (Self.spacing + Self.chipHeight))
                }
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: selectedTarget == nil ? "bubble.left.and.bubble.right" : "person.crop.circle")
                        .font(.system(size: 14, weight: .semibold))
                    Text(L10n.lookup("让谁回复？"))
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(.secondary)
                    Text(summary)
                        .font(.system(size: 13, weight: .semibold))
                        .lineLimit(1)
                    Spacer(minLength: 0)
                    Image(systemName: "chevron.down")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundStyle(.secondary)
                        .rotationEffect(.degrees(isExpanded ? 180 : 0))
                }
                .foregroundStyle(.primary)
                .padding(.horizontal, 12)
                .frame(height: 36)
                .background(Color.primary.opacity(0.045), in: Capsule())
                .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("groupReplyControl.expand")

            if isExpanded {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        replyChip(title: L10n.lookup("全员"), systemName: "bubble.left.and.bubble.right", selected: selectedTarget == nil) {
                            model.selectGroupReplyTarget(nil, conversationID: conversationID)
                        }

                        ForEach(members) { assistant in
                            replyChip(title: assistant.name, profile: assistant, selected: selectedTarget?.id == assistant.id) {
                                model.selectGroupReplyTarget(assistant.id.uuidString, conversationID: conversationID)
                            }
                        }

                        if selectedTarget == nil && members.count > 1 {
                            Menu {
                                Button(L10n.lookup("无")) { setReplyRounds(0) }
                                Button(L10n.lookup("1轮")) { setReplyRounds(1) }
                                Button(L10n.lookup("2轮")) { setReplyRounds(2) }
                                Button(L10n.lookup("3轮")) { setReplyRounds(3) }
                            } label: {
                                chipLabel(
                                    title: rounds == 0 ? L10n.lookup("互聊：无") : L10n.format("互聊：%@轮", [String(describing: rounds)]),
                                    systemName: "arrow.trianglehead.2.clockwise.rotate.90",
                                    selected: rounds > 0
                                )
                            }
                            .buttonStyle(.plain)

                            Button {
                                guard DrawerInlineActionTapGate.allowsAction else { return }
                                model.setGroupRandomFirst(!randomFirst, conversationID: conversationID)
                            } label: {
                                chipLabel(title: L10n.lookup("随机先手"), systemName: "shuffle", selected: randomFirst)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, 2)
                    .background(DrawerHorizontalScrollProbe())
                }
                .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
    }

    private func replyChip(
        title: String,
        systemName: String? = nil,
        profile: AssistantProfile? = nil,
        selected: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button {
            guard DrawerInlineActionTapGate.allowsAction else { return }
            action()
        } label: {
            HStack(spacing: 6) {
                if let profile {
                    AssistantAvatarView(profile: profile, size: 22)
                } else if let systemName {
                    Image(systemName: systemName)
                        .font(.system(size: 13, weight: .semibold))
                }
                Text(title)
                    .font(.system(size: 13, weight: .semibold))
                    .lineLimit(1)
            }
            .padding(.horizontal, 10)
            .frame(height: Self.chipHeight)
            .background(selected ? Color.accentColor.opacity(0.18) : Color.primary.opacity(0.055), in: Capsule())
            .foregroundStyle(selected ? Color.accentColor : .primary)
        }
        .buttonStyle(.plain)
    }

    private func setReplyRounds(_ rounds: Int) {
        guard DrawerInlineActionTapGate.allowsAction else { return }
        model.setGroupReplyRounds(rounds, conversationID: conversationID)
    }

    private func chipLabel(title: String, systemName: String, selected: Bool) -> some View {
        HStack(spacing: 6) {
            Image(systemName: systemName)
                .font(.system(size: 13, weight: .semibold))
            Text(title)
                .font(.system(size: 13, weight: .semibold))
        }
        .padding(.horizontal, 10)
        .frame(height: Self.chipHeight)
        .background(selected ? Color.accentColor.opacity(0.18) : Color.primary.opacity(0.055), in: Capsule())
        .foregroundStyle(selected ? Color.accentColor : .primary)
    }
}

struct GlassSurface<S: Shape>: View {
    let shape: S
    var backgroundOpacity: Double = 0

    var body: some View {
        if #available(iOS 26.0, *) {
            shape
                .fill(Color(uiColor: .systemBackground).opacity(backgroundOpacity))
                .glassEffect(
                    .regular.tint(Color(uiColor: .systemBackground).opacity(backgroundOpacity * 0.18)),
                    in: shape
                )
        } else {
            shape
                .fill(.ultraThinMaterial)
                .overlay(shape.fill(Color(uiColor: .systemBackground).opacity(backgroundOpacity * 0.32)))
        }
    }
}

// Keep draft reads in the fields and the measurement observer, so that
// a keystroke that leaves the geometry unchanged can keep the hosted root.
private struct ComposerContents<Content: View>: View {
    @ViewBuilder let content: () -> Content
    var body: some View { content() }
}

import SwiftUI
import UIKit

extension Array where Element: Identifiable {
    func index(ofID id: Element.ID, hint: Int) -> Int? {
        if indices.contains(hint), self[hint].id == id { return hint }
        return firstIndex { $0.id == id }
    }
}

@MainActor
func editableDraftRows<Item: Identifiable, Row: View>(
    _ items: Binding<[Item]>,
    @ViewBuilder content: @escaping (Int, Binding<Item>) -> Row
) -> some DynamicViewContent {
    let displayed = items.wrappedValue
    let rows = displayed.indices.lazy.map { (index: $0, item: displayed[$0]) }
    return ForEach(rows, id: \.item.id) { row in
        content(row.index, draftRowBinding(for: row.item, at: row.index, in: items))
    }
}

@MainActor
func deletableDraftRows<Item: Identifiable, Row: View>(
    _ items: Binding<[Item]>,
    @ViewBuilder content: @escaping (Binding<Item>) -> Row
) -> some DynamicViewContent {
    let displayed = items.wrappedValue
    return editableDraftRows(items) { _, item in content(item) }
        .onDelete { offsets in
            let current = items.wrappedValue
            let indices = IndexSet(offsets.compactMap { index in
                guard displayed.indices.contains(index) else { return nil }
                return current.index(ofID: displayed[index].id, hint: index)
            })
            if !indices.isEmpty { items.wrappedValue.remove(atOffsets: indices) }
        }
}

@MainActor
func draftRowBinding<Item: Identifiable>(
    for item: Item, at displayedIndex: Int, in items: Binding<[Item]>
) -> Binding<Item> {
    let id = item.id

    // SwiftUI can still refresh a control while its row is disappearing.
    return Binding(
        get: {
            let values = items.wrappedValue
            guard let index = values.index(ofID: id, hint: displayedIndex) else { return item }
            return values[index]
        },
        set: { updated, transaction in
            guard let index = items.wrappedValue.index(ofID: id, hint: displayedIndex) else { return }
            items.transaction(transaction).wrappedValue[index] = updated
        }
    )
}

/// Native alert with an explicit order. SwiftUI inserts a bottom Cancel action
/// when a destructive action has no cancel-role peer, preventing Discard last.
struct DraftExitConfirmation: UIViewControllerRepresentable {
    @Binding var isPresented: Bool
    let title: String
    let onSave: () -> Void
    let onDiscard: () -> Void
    var message: String? = nil
    var saveTitle: String? = nil
    var discardTitle: String? = nil
    var keepEditingTitle: String? = nil
    var showsSave = true
    var saveEnabled = true

    func makeUIViewController(context: Context) -> Controller { Controller() }
    func updateUIViewController(_ controller: Controller, context: Context) {
        controller.requested = isPresented
        controller.alertTitle = title
        controller.alertMessage = message ?? L10n.lookup("你的修改尚未保存。")
        controller.saveTitle = saveTitle ?? L10n.lookup("保存并离开")
        controller.discardTitle = discardTitle ?? L10n.lookup("不保存")
        controller.keepEditingTitle = keepEditingTitle ?? L10n.lookup("继续编辑")
        controller.showsSave = showsSave
        controller.saveEnabled = saveEnabled
        controller.onClose = { isPresented = false }
        controller.onSave = onSave
        controller.onDiscard = onDiscard
        controller.updatePresentation()
    }
    static func dismantleUIViewController(_ controller: Controller, coordinator: ()) {
        controller.requested = false
        controller.updatePresentation()
    }

    final class Controller: UIViewController {
        var requested = false
        var alertTitle = ""
        var alertMessage = ""
        var saveTitle = ""
        var discardTitle = ""
        var keepEditingTitle = ""
        var showsSave = true
        var saveEnabled = true
        var onClose: () -> Void = {}
        var onSave: () -> Void = {}
        var onDiscard: () -> Void = {}
        private weak var ownedAlert: UIAlertController?

        override func loadView() {
            view = UIView()
            view.isUserInteractionEnabled = false
        }
        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            updatePresentation()
        }
        func updatePresentation() {
            guard requested else {
                ownedAlert?.dismiss(animated: true)
                ownedAlert = nil
                return
            }
            guard viewIfLoaded?.window != nil, ownedAlert == nil,
                  presentedViewController == nil else { return }
            let alert = UIAlertController(title: alertTitle, message: alertMessage, preferredStyle: .alert)
            if showsSave {
                let save = UIAlertAction(title: saveTitle, style: .default) { [weak self] _ in
                    self?.finish(.save)
                }
                save.isEnabled = saveEnabled
                alert.addAction(save)
            }
            alert.addAction(UIAlertAction(title: keepEditingTitle, style: .default) { [weak self] _ in
                self?.finish(.keepEditing)
            })
            alert.addAction(UIAlertAction(title: discardTitle, style: .destructive) { [weak self] _ in
                self?.finish(.discard)
            })
            ownedAlert = alert
            present(alert, animated: true)
        }
        private enum Choice { case save, keepEditing, discard }
        private func finish(_ choice: Choice) {
            requested = false
            ownedAlert = nil
            onClose()
            switch choice {
            case .save: onSave()
            case .keepEditing: break
            case .discard: onDiscard()
            }
        }
    }
}

/// Intercepts only the sheet containing this probe. It never follows a presented
/// child sheet, and restores the previous delegate only while it still owns it.
struct DraftDismissObserver: UIViewControllerRepresentable {
    let hasUnsavedChanges: Bool
    let onAttempt: () -> Void
    var onDismiss: () -> Void = {}

    func makeUIViewController(context: Context) -> Controller { Controller() }

    func updateUIViewController(_ controller: Controller, context: Context) {
        controller.hasUnsavedChanges = hasUnsavedChanges
        controller.onAttempt = onAttempt
        controller.onDismiss = onDismiss
        controller.installIfPossible()
        // The first update can precede containment in the hosting controller.
        DispatchQueue.main.async { [weak controller] in controller?.installIfPossible() }
    }

    static func dismantleUIViewController(_ controller: Controller, coordinator: ()) {
        controller.uninstall()
    }

    final class Controller: UIViewController, UIAdaptivePresentationControllerDelegate {
        var hasUnsavedChanges = false
        var onAttempt: () -> Void = {}
        var onDismiss: () -> Void = {}
        private weak var observedPresentation: UIPresentationController?
        private weak var previousDelegate: (any UIAdaptivePresentationControllerDelegate)?
        private var isDismantled = false

        override func loadView() {
            view = UIView()
            view.isUserInteractionEnabled = false
        }

        override func didMove(toParent parent: UIViewController?) {
            super.didMove(toParent: parent)
            installIfPossible()
        }

        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            installIfPossible()
        }

        func installIfPossible() {
            guard !isDismantled else { return }
            var ancestor = parent
            while let controller = ancestor {
                // UIKit forwards presentingViewController through containment.
                // A pushed navigation container can therefore look presented
                // without actually owning the enclosing sheet.
                if let presenter = controller.presentingViewController,
                   presenter.presentedViewController === controller,
                   let presentation = controller.presentationController,
                   presentation.presentedViewController === controller {
                    if observedPresentation !== presentation {
                        restoreDelegate()
                        observedPresentation = presentation
                    }
                    if presentation.delegate !== self {
                        // SwiftUI may replace its delegate while updating this
                        // same sheet. Forward to the new delegate, never a stale one.
                        previousDelegate = presentation.delegate
                        presentation.delegate = self
                    }
                    return
                }
                ancestor = controller.parent
            }
        }

        func uninstall() {
            isDismantled = true
            restoreDelegate()
            onAttempt = {}
            onDismiss = {}
        }

        private func restoreDelegate() {
            if let presentation = observedPresentation, presentation.delegate === self {
                presentation.delegate = previousDelegate
            }
            observedPresentation = nil
            previousDelegate = nil
        }

        func presentationControllerShouldDismiss(_ presentationController: UIPresentationController) -> Bool {
            !hasUnsavedChanges
                && (previousDelegate?.presentationControllerShouldDismiss?(presentationController) ?? true)
        }

        func presentationControllerDidAttemptToDismiss(_ presentationController: UIPresentationController) {
            if hasUnsavedChanges { onAttempt() }
            previousDelegate?.presentationControllerDidAttemptToDismiss?(presentationController)
        }

        func presentationControllerWillDismiss(_ presentationController: UIPresentationController) {
            previousDelegate?.presentationControllerWillDismiss?(presentationController)
        }

        func presentationControllerDidDismiss(_ presentationController: UIPresentationController) {
            onDismiss()
            previousDelegate?.presentationControllerDidDismiss?(presentationController)
        }
    }
}

// A dirty draft recognizes the back swipe before UIKit can pop. Use the
// documented failure relationship for both native recognizers; their delegates,
// enabled state and clean interactive transitions stay owned by UIKit.
struct DraftNavigationGuard: UIViewControllerRepresentable {
    let hasUnsavedChanges: Bool
    let onAttempt: () -> Void

    func makeUIViewController(context: Context) -> Controller { Controller() }
    func updateUIViewController(_ controller: Controller, context: Context) {
        controller.hasUnsavedChanges = hasUnsavedChanges
        controller.onAttempt = onAttempt
        controller.installIfPossible()
        DispatchQueue.main.async { [weak controller] in controller?.installIfPossible() }
    }
    static func dismantleUIViewController(_ controller: Controller, coordinator: ()) {
        controller.uninstall()
    }

    final class Controller: UIViewController, UIGestureRecognizerDelegate {
        var hasUnsavedChanges = false {
            didSet { backAttempt.isEnabled = hasUnsavedChanges }
        }
        var onAttempt: () -> Void = {}
        private var isVisible = false
        private lazy var backAttempt = UIPanGestureRecognizer(target: self, action: #selector(didPan(_:)))

        override func loadView() {
            view = UIView()
            view.isUserInteractionEnabled = false
        }
        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            isVisible = true
            installIfPossible()
        }
        override func viewWillDisappear(_ animated: Bool) {
            super.viewWillDisappear(animated)
            uninstall()
        }
        func installIfPossible() {
            guard isVisible, viewIfLoaded?.window != nil,
                  let navigationController, backAttempt.view !== navigationController.view else { return }
            backAttempt.delegate = self
            backAttempt.maximumNumberOfTouches = 1
            backAttempt.isEnabled = hasUnsavedChanges
            navigationController.view.addGestureRecognizer(backAttempt)
            navigationController.interactivePopGestureRecognizer?.require(toFail: backAttempt)
            if #available(iOS 26.0, *) {
                navigationController.interactiveContentPopGestureRecognizer?.require(toFail: backAttempt)
            }
        }
        func uninstall() {
            isVisible = false
            backAttempt.isEnabled = false
            backAttempt.view?.removeGestureRecognizer(backAttempt)
        }
        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            guard hasUnsavedChanges, let navigationController,
                  navigationController.viewControllers.count > 1,
                  navigationController.presentedViewController == nil else { return false }
            let velocity = backAttempt.velocity(in: navigationController.view)
            let direction: CGFloat = navigationController.view.effectiveUserInterfaceLayoutDirection == .rightToLeft ? -1 : 1
            return velocity.x * direction > abs(velocity.y)
        }
        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            // Text selection and controls retain their own horizontal gestures.
            var touched = touch.view
            while let current = touched, current !== gestureRecognizer.view {
                if current is UITextView || current is UIControl { return false }
                touched = current.superview
            }
            return true
        }
        @objc private func didPan(_ gesture: UIPanGestureRecognizer) {
            if gesture.state == .began { onAttempt() }
        }
    }
}

import SwiftUI
import UIKit

private final class AudioFeedbackInputView: UIInputView, UIInputViewAudioFeedback {
    var enableInputClicksWhenVisible: Bool { true }
}

final class KeyboardViewController: UIInputViewController {
    private static let keyboardHeight: CGFloat = 154
    private static let accessibilityKeyboardHeight: CGFloat = 176

    private let viewModel = KeyboardViewModel()
    private var hostLifecycleObservers: [NSObjectProtocol] = []
    private var contentSizeTraitRegistration: (any UITraitChangeRegistration)?
    private var heightConstraint: NSLayoutConstraint?
    private weak var hostingController: UIHostingController<DictationKeyboardView>?

    override func loadView() {
        let feedbackInputView = AudioFeedbackInputView(frame: .zero, inputViewStyle: .keyboard)
        feedbackInputView.allowsSelfSizing = true
        self.inputView = feedbackInputView
    }

    isolated deinit {
        for observer in hostLifecycleObservers {
            NotificationCenter.default.removeObserver(observer)
        }
        viewModel.teardown()
    }

    override func viewDidLoad() {
        super.viewDidLoad()

        inputView?.allowsSelfSizing = true
        view.backgroundColor = .clear

        viewModel.bind(
            proxyProvider: { [weak self] in
                self?.textDocumentProxy
            },
            advanceInputMode: { [weak self] in
                self?.advanceToNextInputMode()
            },
            handleInputModeList: { [weak self] fromView, event in
                self?.handleInputModeList(from: fromView, with: event)
            }
        )

        installHeightConstraint()
        installKeyboardView()
        installHostLifecycleObservers()
        contentSizeTraitRegistration = registerForTraitChanges([UITraitPreferredContentSizeCategory.self]) { (self: KeyboardViewController, _) in
            self.updateHeightForSafeAreaIfNeeded()
        }
        syncKeyboardAppearance()
        viewModel.handleLoad(hostView: view, hasFullAccess: hasFullAccess)
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        syncKeyboardAppearance()
        updateHeightForSafeAreaIfNeeded()
        viewModel.handleAppear(
            hostView: view,
            hasFullAccess: hasFullAccess,
            needsInputModeSwitchKey: needsInputModeSwitchKey
        )
        viewModel.handleLayoutMetricsChanged(
            needsInputModeSwitchKey: needsInputModeSwitchKey,
            isLandscape: currentIsLandscape()
        )
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        syncKeyboardAppearance()
        updateHeightForSafeAreaIfNeeded()
        viewModel.handleLayoutMetricsChanged(
            needsInputModeSwitchKey: needsInputModeSwitchKey,
            isLandscape: currentIsLandscape()
        )
        viewModel.handleDidAppear()
    }

    override func viewSafeAreaInsetsDidChange() {
        super.viewSafeAreaInsetsDidChange()
        updateHeightForSafeAreaIfNeeded()
    }

    override func viewWillLayoutSubviews() {
        super.viewWillLayoutSubviews()
        updateHeightForSafeAreaIfNeeded()
        viewModel.handleLayoutMetricsChanged(
            needsInputModeSwitchKey: needsInputModeSwitchKey,
            isLandscape: currentIsLandscape()
        )
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        updateHeightForSafeAreaIfNeeded()
        viewModel.handleLayoutMetricsChanged(
            needsInputModeSwitchKey: needsInputModeSwitchKey,
            isLandscape: currentIsLandscape()
        )
    }

    override func viewWillTransition(to size: CGSize, with coordinator: any UIViewControllerTransitionCoordinator) {
        super.viewWillTransition(to: size, with: coordinator)
        coordinator.animate(alongsideTransition: nil) { [weak self] _ in
            guard let self else { return }
            self.updateHeightForSafeAreaIfNeeded()
            self.viewModel.handleLayoutMetricsChanged(
                needsInputModeSwitchKey: self.needsInputModeSwitchKey,
                isLandscape: self.currentIsLandscape()
            )
        }
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        viewModel.handleDisappear()
    }

    override func textDidChange(_ textInput: (any UITextInput)?) {
        super.textDidChange(textInput)
        syncKeyboardAppearance()
        viewModel.handleLayoutMetricsChanged(
            needsInputModeSwitchKey: needsInputModeSwitchKey,
            isLandscape: currentIsLandscape()
        )
        viewModel.handleTextDidChange()
    }

    override func didReceiveMemoryWarning() {
        super.didReceiveMemoryWarning()
        viewModel.handleMemoryWarning()
    }

    // MARK: - Private Setup

    private var baseKeyboardHeight: CGFloat {
        traitCollection.preferredContentSizeCategory.isAccessibilityCategory
            ? Self.accessibilityKeyboardHeight
            : Self.keyboardHeight
    }

    private func installHeightConstraint() {
        guard let targetView = inputView ?? view else { return }
        let constraint = targetView.heightAnchor.constraint(equalToConstant: baseKeyboardHeight)
        constraint.priority = UILayoutPriority(999)
        constraint.isActive = true
        heightConstraint = constraint
    }

    private func updateHeightForSafeAreaIfNeeded() {
        guard let heightConstraint else { return }
        let extraBottom = UIDevice.current.userInterfaceIdiom == .pad ? view.safeAreaInsets.bottom : 0
        let desired = baseKeyboardHeight + extraBottom
        if abs(heightConstraint.constant - desired) > 0.5 {
            heightConstraint.constant = desired
        }
    }

    private func syncKeyboardAppearance() {
        let appearance = textDocumentProxy.keyboardAppearance ?? .default
        viewModel.handleKeyboardAppearanceChanged(appearance)
        let style: UIUserInterfaceStyle
        switch appearance {
        case .dark:
            style = .dark
        case .light:
            style = .light
        case .default:
            style = .unspecified
        @unknown default:
            style = .unspecified
        }
        if hostingController?.overrideUserInterfaceStyle != style {
            hostingController?.overrideUserInterfaceStyle = style
        }
    }

    private func installKeyboardView() {
        let controller = UIHostingController(rootView: DictationKeyboardView(viewModel: viewModel))
        controller.sizingOptions = []
        controller.view.backgroundColor = .clear
        controller.view.translatesAutoresizingMaskIntoConstraints = false

        addChild(controller)
        view.addSubview(controller.view)

        NSLayoutConstraint.activate([
            controller.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            controller.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            controller.view.topAnchor.constraint(equalTo: view.topAnchor),
            controller.view.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])

        controller.didMove(toParent: self)
        hostingController = controller
    }

    private func installHostLifecycleObservers() {
        let center = NotificationCenter.default
        let resignObserver = center.addObserver(
            forName: .NSExtensionHostWillResignActive,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.viewModel.handleDisappear()
            }
        }
        let backgroundObserver = center.addObserver(
            forName: .NSExtensionHostDidEnterBackground,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.viewModel.handleDisappear()
            }
        }
        let activeObserver = center.addObserver(
            forName: .NSExtensionHostDidBecomeActive,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.handleHostReturnedActive()
            }
        }
        let foregroundObserver = center.addObserver(
            forName: .NSExtensionHostWillEnterForeground,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.handleHostReturnedActive()
            }
        }
        hostLifecycleObservers = [resignObserver, backgroundObserver, activeObserver, foregroundObserver]
    }

    private func handleHostReturnedActive() {
        guard isViewLoaded, view.window != nil else { return }
        syncKeyboardAppearance()
        updateHeightForSafeAreaIfNeeded()
        viewModel.handleHostDidBecomeActive(
            hostView: view,
            hasFullAccess: hasFullAccess,
            needsInputModeSwitchKey: needsInputModeSwitchKey
        )
        viewModel.handleLayoutMetricsChanged(
            needsInputModeSwitchKey: needsInputModeSwitchKey,
            isLandscape: currentIsLandscape()
        )
    }

    private func currentIsLandscape() -> Bool {
        if let windowScene = view.window?.windowScene {
            let orientation = windowScene.effectiveGeometry.interfaceOrientation
            if orientation.isLandscape {
                return true
            }
            if orientation.isPortrait {
                return false
            }
        }
        if let screenBounds = view.window?.screen.bounds,
           screenBounds.width > 0,
           screenBounds.height > 0 {
            return screenBounds.width > screenBounds.height
        }
        return traitCollection.verticalSizeClass == .compact
    }
}

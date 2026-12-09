import SwiftUI
import UIKit

final class KeyboardViewController: UIInputViewController {
    private static let keyboardHeight: CGFloat = 154

    private let viewModel = KeyboardViewModel()
    private var hostLifecycleObservers: [NSObjectProtocol] = []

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
            },
            openURL: { [weak self] url in
                self?.openURLInHostApp(url)
            }
        )

        installHeightConstraint()
        installKeyboardView()
        installHostLifecycleObservers()
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        viewModel.handleAppear(
            hostView: view,
            hasFullAccess: hasFullAccess,
            needsInputModeSwitchKey: needsInputModeSwitchKey
        )
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        viewModel.handleDidAppear()
    }

    override func viewWillLayoutSubviews() {
        super.viewWillLayoutSubviews()
        viewModel.handleInputModeSwitchKeyChanged(needsInputModeSwitchKey)
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        viewModel.handleDisappear()
    }

    override func textDidChange(_ textInput: (any UITextInput)?) {
        super.textDidChange(textInput)
        viewModel.handleInputModeSwitchKeyChanged(needsInputModeSwitchKey)
        viewModel.handleTextDidChange()
    }

    override func didReceiveMemoryWarning() {
        super.didReceiveMemoryWarning()
        viewModel.handleMemoryWarning()
    }

    // MARK: - Private Setup

    private func installHeightConstraint() {
        guard let targetView = inputView ?? view else { return }
        let constraint = targetView.heightAnchor.constraint(equalToConstant: Self.keyboardHeight)
        constraint.priority = UILayoutPriority(999)
        constraint.isActive = true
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
        hostLifecycleObservers = [resignObserver, backgroundObserver]
    }

    private func openURLInHostApp(_ url: URL) {
        extensionContext?.open(url, completionHandler: nil)
    }
}

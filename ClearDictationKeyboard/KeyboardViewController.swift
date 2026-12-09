import SwiftUI
import UIKit

final class KeyboardViewController: UIInputViewController {
    private static let keyboardHeight: CGFloat = 154

    private let viewModel = KeyboardViewModel()
    private var hostingController: UIHostingController<DictationKeyboardView>?
    private var heightConstraint: NSLayoutConstraint?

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
            openURL: { [weak self] url in
                self?.openURLInHostApp(url)
            }
        )

        installHeightConstraint()
        installKeyboardView()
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
        let targetView = inputView ?? view!
        let constraint = targetView.heightAnchor.constraint(equalToConstant: Self.keyboardHeight)
        constraint.priority = UILayoutPriority(999)
        constraint.isActive = true
        heightConstraint = constraint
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

    private func openURLInHostApp(_ url: URL) {
        extensionContext?.open(url, completionHandler: nil)
    }
}

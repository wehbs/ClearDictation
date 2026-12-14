import SwiftUI

struct ContentView: View {
    @Bindable var viewModel: AppViewModel
    @State private var openScratchpadAfterSetup = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.undoManager) private var undoManager

    var body: some View {
        NavigationStack(path: $viewModel.navigationPath) {
            HomeView(viewModel: viewModel)
                .navigationDestination(for: AppRoute.self) { route in
                    switch route {
                    case .settings:
                        SettingsPage(viewModel: viewModel)
                    case .historySettings:
                        ScrollViewReader { scroll in
                            SettingsPage(viewModel: viewModel)
                                .onAppear { scroll.scrollTo(route, anchor: .center) }
                        }
                    case .licenses:
                        ThirdPartyLicensesPage()
                    case .dictionary:
                        DictionaryView(viewModel: viewModel)
                    case .snippets:
                        SnippetsView(viewModel: viewModel)
                    case .history:
                        HistoryPage(viewModel: viewModel)
                    case .historyDetail(let id):
                        HistoryDetailDestination(viewModel: viewModel, itemID: id)
                    }
                }
        }
        .preferredColorScheme(.dark)
        .tint(AppTheme.accent)
        .sheet(
            item: $viewModel.activeRootSheet,
            onDismiss: {
                viewModel.presentQueuedRootSheetIfNeeded()
                if openScratchpadAfterSetup {
                    openScratchpadAfterSetup = false
                    if viewModel.activeRootSheet == nil {
                        viewModel.showScratchpad()
                    }
                }
            }
        ) { sheet in
            switch sheet {
            case .onboarding:
                OnboardingSheetView(
                    viewModel: viewModel,
                    onOpenSettings: {
                        viewModel.isOnboardingPresented = false
                        viewModel.show(.settings)
                    },
                    onOpenScratchpad: {
                        // Focus the editor after the sheet releases the keyboard safe area.
                        openScratchpadAfterSetup = true
                        viewModel.isOnboardingPresented = false
                    }
                )
                .tint(AppTheme.accent)

            case .importTemplate(let template):
                TemplateImportSheet(viewModel: viewModel, template: template)
                    .tint(AppTheme.accent)
            }
        }
        .overlay(alignment: .bottom) {
            if !viewModel.isEditingScratchpad, let banner = PlainToastBanner(viewModel) {
                banner
                    .padding(.horizontal, 16)
                    .padding(.bottom, 20)
                    .transition(
                        reduceMotion
                            ? .opacity
                            : .move(edge: .bottom).combined(with: .opacity)
                    )
            }
        }
        .animation(
            reduceMotion ? .easeInOut(duration: 0.16) : AppMotion.settle,
            value: viewModel.toastMessage
        )
        .onAppear {
            viewModel.undoManager = undoManager
        }
        .onChange(of: undoManager) { _, newValue in
            viewModel.undoManager = newValue
        }
    }
}

extension PlainToastBanner {
    init?(_ viewModel: AppViewModel) {
        guard let message = viewModel.toastMessage else { return nil }
        self.init(
            message: message,
            isError: viewModel.toastIsError,
            actionTitle: viewModel.toastActionTitle,
            onAction: viewModel.performToastAction
        )
    }
}

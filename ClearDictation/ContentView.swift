import SwiftUI

struct ContentView: View {
    @Bindable var viewModel: AppViewModel

    var body: some View {
        NavigationStack(path: $viewModel.navigationPath) {
            HomeView(viewModel: viewModel)
                .navigationDestination(for: AppRoute.self) { route in
                    switch route {
                    case .settings:
                        SettingsPage(viewModel: viewModel)
                    case .dictionary:
                        DictionaryView(viewModel: viewModel)
                    case .history:
                        HistoryPage(viewModel: viewModel)
                    case .scratchpad:
                        ScratchpadView(viewModel: viewModel)
                    case .licenses:
                        ThirdPartyLicensesPage()
                    }
                }
        }
        .preferredColorScheme(.dark)
        .tint(AppTheme.textBase)
        .sheet(
            item: $viewModel.activeRootSheet,
            onDismiss: {
                viewModel.presentQueuedRootSheetIfNeeded()
            }
        ) { sheet in
            switch sheet {
            case .onboarding:
                OnboardingSheetView(
                    viewModel: viewModel,
                    onOpenSettings: {
                        viewModel.isOnboardingPresented = false
                        viewModel.navigationPath = [.settings]
                    }
                )
                .preferredColorScheme(.dark)
                .tint(AppTheme.textBase)

            case .importTemplate(let template):
                TemplateImportSheet(viewModel: viewModel, template: template)
                    .preferredColorScheme(.dark)
                    .tint(AppTheme.textBase)
            }
        }
        .overlay(alignment: .bottom) {
            if let toast = viewModel.toastMessage {
                PlainToastBanner(message: toast, isError: viewModel.toastIsError)
                    .padding(.horizontal, 16)
                    .padding(.bottom, 20)
                    .allowsHitTesting(false)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(AppMotion.settle, value: viewModel.toastMessage)
    }
}

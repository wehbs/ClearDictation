import SwiftUI

struct ContentView: View {
    @Bindable var viewModel: AppViewModel
    @Namespace private var pages
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.undoManager) private var undoManager

    var body: some View {
        NavigationStack(path: $viewModel.navigationPath) {
            HomeView(viewModel: viewModel, pages: pages)
                .navigationDestination(for: AppRoute.self) { route in
                    Group {
                        switch route {
                        case .settings:
                            SettingsPage(viewModel: viewModel, pages: pages)
                        case .licenses:
                            ThirdPartyLicensesPage()
                        case .dictionary:
                            DictionaryView(viewModel: viewModel)
                        case .snippets:
                            SnippetsView(viewModel: viewModel)
                        case .history:
                            HistoryPage(viewModel: viewModel, pages: pages)
                        case .historyDetail(let id):
                            HistoryDetailDestination(viewModel: viewModel, itemID: id)
                        }
                    }
                    // Keep the system Back button in the Duo rail. PageHeading draws the title.
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar(removing: .title)
                    .navigationTransition(.zoom(sourceID: route, in: pages))
                }
        }
        .preferredColorScheme(.dark)
        .tint(AppTheme.accent)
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
                        viewModel.show(.settings)
                    }
                )
                .tint(AppTheme.accent)

            case .importTemplate(let template):
                TemplateImportSheet(viewModel: viewModel, template: template)
                    .tint(AppTheme.accent)
            }
        }
        .overlay(alignment: .bottom) {
            if let toast = viewModel.toastMessage {
                PlainToastBanner(
                    message: toast,
                    isError: viewModel.toastIsError,
                    actionTitle: viewModel.toastActionTitle,
                    onAction: viewModel.toastActionTitle != nil ? { viewModel.performToastAction() } : nil
                )
                .padding(.horizontal, 16)
                .padding(.bottom, 20)
                .allowsHitTesting(viewModel.toastActionTitle != nil)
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

import SwiftUI

struct ContentView: View {
    @Bindable var viewModel: AppViewModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.undoManager) private var undoManager

    var body: some View {
        TabView(selection: $viewModel.selectedTab) {
            Tab("Scratchpad", systemImage: "square.and.pencil", value: AppTab.scratchpad) {
                NavigationStack(path: $viewModel.navigationPath) {
                    HomeView(viewModel: viewModel)
                        .navigationDestination(for: AppRoute.self) { route in
                            switch route {
                            case .settings:
                                SettingsPage(viewModel: viewModel)
                            case .licenses:
                                ThirdPartyLicensesPage()
                            }
                        }
                }
            }
            Tab("Dictionary", systemImage: "text.book.closed", value: AppTab.dictionary) {
                NavigationStack { DictionaryView(viewModel: viewModel) }
            }
            Tab("Snippets", systemImage: "text.quote", value: AppTab.snippets) {
                NavigationStack { SnippetsView(viewModel: viewModel) }
            }
            Tab("History", systemImage: "clock", value: AppTab.history) {
                NavigationStack(path: $viewModel.historyPath) {
                    HistoryPage(viewModel: viewModel)
                        .navigationDestination(for: UUID.self) { id in
                            HistoryDetailDestination(viewModel: viewModel, itemID: id)
                        }
                }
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
                        viewModel.showSettings()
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
                .padding(.bottom, 82)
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

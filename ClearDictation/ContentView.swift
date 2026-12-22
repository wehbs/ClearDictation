import SwiftUI

struct ContentView: View {
    @Bindable var viewModel: AppViewModel
    @State private var openScratchpadAfterSetup = false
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
                    case .cleanupFallback:
                        CleanupFallbackPage(viewModel: viewModel)
                    case .customInstructions:
                        CustomInstructionsPage(viewModel: viewModel)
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
                viewModel.clearPendingOnboardingReturnFromSettings()
                viewModel.refreshLiveState()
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
        .alert(
            "Couldn’t Import File",
            isPresented: Binding(
                get: { viewModel.importErrorMessage != nil },
                set: { if !$0 { viewModel.importErrorMessage = nil } }
            )
        ) {
            Button("OK", role: .cancel) {}
        } message: {
            if let message = viewModel.importErrorMessage {
                Text(message)
            }
        }
        .onAppear {
            viewModel.undoManager = undoManager
            viewModel.presentRestoredOnboardingIfNeeded()
        }
        .onChange(of: undoManager) { _, newValue in
            viewModel.undoManager = newValue
        }
    }
}

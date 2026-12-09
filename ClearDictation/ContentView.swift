import ClearDictationKit
import SwiftUI

struct ContentView: View {
    @Bindable var viewModel: AppViewModel
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        NavigationStack(path: $viewModel.navigationPath) {
            HomeView(viewModel: viewModel)
                .navigationDestination(for: AppRoute.self) { route in
                    switch route {
                    case .dictation:
                        DictationSettingsPage(viewModel: viewModel)
                    case .dictionary:
                        DictionaryView(viewModel: viewModel)
                    case .apiKeys:
                        APIKeysAndCleanupPage(viewModel: viewModel)
                    case .history:
                        HistoryAndPrivacyPage(viewModel: viewModel)
                    case .scratchpad:
                        ScratchpadView(viewModel: viewModel)
                    }
                }
        }
        .preferredColorScheme(.dark)
        .tint(AppTheme.textBase)
        .sheet(isPresented: $viewModel.isOnboardingPresented) {
            OnboardingSheetView(
                viewModel: viewModel,
                onOpenAPIKeys: {
                    viewModel.isOnboardingPresented = false
                    viewModel.navigationPath = [.apiKeys]
                }
            )
            .preferredColorScheme(.dark)
        }
        .overlay(alignment: .bottom) {
            if let toast = viewModel.toastMessage {
                PlainToastBanner(message: toast)
                    .padding(.bottom, 20)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(AppMotion.settle, value: viewModel.toastMessage)
        .onChange(of: scenePhase) { _, newPhase in
            if newPhase == .active {
                viewModel.refreshLiveState()
            }
        }
    }
}

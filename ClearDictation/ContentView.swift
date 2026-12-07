import SwiftUI

struct ContentView: View {
    @Bindable var viewModel: AppViewModel

    var body: some View {
        TabView(selection: $viewModel.selectedTab) {
            Tab("Setup", systemImage: "mic.fill", value: AppTab.setup) {
                SetupAndTestView(
                    viewModel: viewModel,
                    onOpenSettingsTab: { viewModel.selectedTab = .settings },
                    onOpenHistoryTab: { viewModel.selectedTab = .history }
                )
            }

            Tab("Settings", systemImage: "slider.horizontal.3", value: AppTab.settings) {
                SettingsView(viewModel: viewModel)
            }

            Tab("Prompt", systemImage: "text.book.closed", value: AppTab.promptAndVocab) {
                VocabularyAndPromptView(viewModel: viewModel)
            }

            Tab("History", systemImage: "clock", value: AppTab.history) {
                HistoryView(viewModel: viewModel)
            }
            .badge(viewModel.heldDictation != nil ? 1 : 0)
        }
    }
}

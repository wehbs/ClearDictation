import SwiftUI

struct ContentView: View {
    @Bindable var viewModel: AppViewModel
    @State private var selectedTab: AppTab = .setup

    var body: some View {
        TabView(selection: $selectedTab) {
            Tab("Setup", systemImage: "mic.fill", value: AppTab.setup) {
                SetupAndTestView(
                    viewModel: viewModel,
                    onOpenSettingsTab: { selectedTab = .settings },
                    onOpenHistoryTab: { selectedTab = .history }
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

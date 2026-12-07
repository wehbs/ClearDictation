import ClearDictationKit
import SwiftUI

struct ContentView: View {
    @Bindable var viewModel: AppViewModel
    @Environment(\.colorScheme) private var systemColorScheme

    private var palette: TactilePalette {
        TactilePalette.resolve(viewModel.config.colorway, systemScheme: systemColorScheme)
    }

    var body: some View {
        ZStack(alignment: .top) {
            TabView(selection: $viewModel.selectedTab) {
                Tab("Home", systemImage: "waveform.circle.fill", value: AppTab.home) {
                    HomeView(viewModel: viewModel)
                }
                .badge(viewModel.heldDictation != nil ? 1 : 0)

                Tab("Dictionary", systemImage: "text.book.closed.fill", value: AppTab.dictionary) {
                    DictionaryView(viewModel: viewModel)
                }

                Tab("Style", systemImage: "slider.horizontal.3", value: AppTab.style) {
                    StyleView(viewModel: viewModel)
                }

                Tab("Scratchpad", systemImage: "square.and.pencil", value: AppTab.scratchpad) {
                    ScratchpadView(viewModel: viewModel)
                }
            }
            .tint(palette.accent)

            if let toast = viewModel.toastMessage {
                CDToastBanner(message: toast, palette: palette)
                    .padding(.top, 56)
                    .transition(.move(edge: .top).combined(with: .opacity))
                    .allowsHitTesting(false)
                    .zIndex(10)
            }
        }
        .preferredColorScheme(viewModel.config.colorway == .auto ? nil : palette.preferredColorScheme)
        .animation(.spring(response: 0.28, dampingFraction: 0.82), value: viewModel.toastMessage)
        .sheet(isPresented: $viewModel.isSettingsPresented) {
            SettingsView(
                viewModel: viewModel,
                onOpenSetupChecklist: {
                    Task { @MainActor in
                        try? await Task.sleep(for: .milliseconds(250))
                        viewModel.isOnboardingPresented = true
                    }
                }
            )
            .preferredColorScheme(viewModel.config.colorway == .auto ? nil : palette.preferredColorScheme)
        }
        .sheet(isPresented: $viewModel.isOnboardingPresented) {
            OnboardingSheetView(
                viewModel: viewModel,
                onOpenSettings: {
                    viewModel.isOnboardingPresented = false
                    Task { @MainActor in
                        try? await Task.sleep(for: .milliseconds(250))
                        viewModel.isSettingsPresented = true
                    }
                },
                onOpenScratchpad: {
                    viewModel.selectedTab = .scratchpad
                }
            )
            .preferredColorScheme(viewModel.config.colorway == .auto ? nil : palette.preferredColorScheme)
        }
    }
}

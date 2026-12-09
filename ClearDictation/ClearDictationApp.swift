import SwiftUI

@main
struct ClearDictationApp: App {
    @State private var viewModel = AppViewModel()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            ContentView(viewModel: viewModel)
                .onOpenURL { url in
                    viewModel.handleDeepLink(url)
                }
                .onChange(of: scenePhase) { _, newPhase in
                    switch newPhase {
                    case .active:
                        viewModel.refreshLiveState()
                        CohereNanoDownloadManager.shared.refreshStatus()
                    case .inactive, .background:
                        viewModel.flushPendingKeySave()
                        viewModel.flushPendingConfigSave()
                    @unknown default:
                        break
                    }
                }
        }
    }
}

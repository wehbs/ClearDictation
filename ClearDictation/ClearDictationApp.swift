import ClearDictationKit
import SwiftUI
import UIKit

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
                        viewModel.clearPendingOnboardingReturnFromSettings()
                        viewModel.refreshLiveState()
                        CohereNanoDownloadManager.shared.refreshStatus()
                        LocalCleanupDownloadManager.shared.refreshStatus()
                        ModelSetupCoordinator.shared.resumeBackgroundInterruptedDownloadsIfNeeded()
                        if viewModel.config.transcriptionEngine == .appleSpeech {
                            let code = DictationLanguage.resolved(from: viewModel.config.language).rawValue
                            CohereNanoDownloadManager.shared.refreshAppleSpeechStatus(languageCode: code)
                        } else {
                            CompanionPronunciationWarmup.shared.prewarmOnAppLaunchIfNeeded()
                        }
                    case .inactive, .background:
                        viewModel.flushPendingConfigSave()
                    @unknown default:
                        break
                    }
                }
                .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardDidShowNotification)) { _ in
                    viewModel.refreshLiveState()
                    CohereNanoDownloadManager.shared.refreshKeyboardWarmupStatus()
                    LocalCleanupDownloadManager.shared.refreshKeyboardWarmupStatus()
                }
                .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardDidHideNotification)) { _ in
                    viewModel.refreshLiveState()
                    CohereNanoDownloadManager.shared.refreshKeyboardWarmupStatus()
                    LocalCleanupDownloadManager.shared.refreshKeyboardWarmupStatus()
                    if viewModel.config.transcriptionEngine == .cohereNano {
                        CompanionPronunciationWarmup.shared.prewarmOnAppLaunchIfNeeded()
                    }
                }
        }
    }
}

import ClearDictationKit
import SwiftUI
import UIKit

final class ClearDictationAppDelegate: NSObject, UIApplicationDelegate {
    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        TemporaryExportFiles.removeAll()
        _ = ModelSetupCoordinator.shared
        BackgroundModelDownloadService.shared.reconnectIfNeeded()
        return true
    }

    func application(
        _ application: UIApplication,
        handleEventsForBackgroundURLSession identifier: String,
        completionHandler: @escaping () -> Void
    ) {
        _ = ModelSetupCoordinator.shared
        BackgroundModelDownloadService.shared.handleBackgroundSessionEvents(
            identifier: identifier,
            completionHandler: completionHandler
        )
    }
}

@main
struct ClearDictationApp: App {
    @UIApplicationDelegateAdaptor(ClearDictationAppDelegate.self) private var appDelegate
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
                        BackgroundModelDownloadService.shared.setAppInBackground(false)
                        viewModel.clearPendingOnboardingReturnFromSettings()
                        viewModel.refreshLiveState()
                        CohereNanoDownloadManager.shared.refreshStatus()
                        LocalCleanupDownloadManager.shared.refreshStatus()
                        BackgroundModelDownloadService.shared.reconnectIfNeeded()
                        ModelSetupCoordinator.shared.resumeBackgroundInterruptedDownloadsIfNeeded()
                        let usesCohere = viewModel.config.transcriptionEngine == .cohereNano
                        CompanionPronunciationWarmup.shared.handleAppBecameActive(
                            resumePendingPrewarm: usesCohere
                        )
                        if viewModel.config.transcriptionEngine == .appleSpeech {
                            let code = DictationLanguage.resolved(from: viewModel.config.language).rawValue
                            CohereNanoDownloadManager.shared.refreshAppleSpeechStatus(languageCode: code)
                        } else {
                            CompanionPronunciationWarmup.shared.prewarmOnAppLaunchIfNeeded()
                        }
                    case .inactive, .background:
                        let isBackground = newPhase == .background
                        BackgroundModelDownloadService.shared.setAppInBackground(isBackground)
                        if isBackground {
                            CompanionPronunciationWarmup.shared.handleAppBackgrounded()
                        }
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

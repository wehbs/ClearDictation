import ClearDictationKit
import SwiftUI

struct OnboardingSheetView: View {
    let viewModel: AppViewModel
    let onOpenSettings: () -> Void
    let onOpenScratchpad: () -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @State private var localModels = CohereNanoDownloadManager.shared
    @State private var localCleanup = LocalCleanupDownloadManager.shared

    private var showsCohereSpeechStep: Bool {
        !viewModel.config.provider.usesDirectAudio
            && viewModel.config.transcriptionEngine == .cohereNano
    }

    private var needsKeyboardOptimization: Bool {
        (showsCohereSpeechStep && localModels.needsKeyboardOptimization)
            || (viewModel.config.provider == .localCleanup && localCleanup.needsKeyboardOptimization)
    }

    var body: some View {
        PlainPageScaffold(title: "Set Up Keyboard", onClose: { dismiss() }) {
            SetupStep(title: "Microphone", complete: viewModel.isMicGranted) {
                Text(microphoneStepSubtitle)
                Button(viewModel.isMicDenied ? "Open iOS Settings" : "Allow Microphone") {
                    if viewModel.isMicDenied { openAppSettings() }
                    else { Task { await viewModel.requestMicrophonePermission() } }
                }
            }

            if showsCohereSpeechStep && localModels.hasResolvedStatus {
                PlainDivider(leading: 36)
                SetupStep(title: "Speech Model", complete: localModels.isInstalled) {
                    if !localModels.isKeyboardHardwareEligible {
                        Text("Cohere Nano requires an 8 GB+ iPhone. Use built-in Apple Speech instead.")
                        Button("Switch to Apple Speech") {
                            viewModel.selectTranscriptionEngine(.appleSpeech)
                        }
                    } else {
                        switch localModels.state {
                        case .notInstalled:
                            Text("Download Cohere Nano (\(localModels.downloadSizeFormatted)) for private on-device dictation.")
                            Button("Download") {
                                localModels.startDownload()
                            }

                        case .downloading(let received, let total):
                            let got = ByteCountFormatter.string(fromByteCount: received, countStyle: .file)
                            let exp = ByteCountFormatter.string(fromByteCount: total, countStyle: .file)
                            Text("Downloading \(got) of \(exp)…")
                            if total > 0 {
                                ProgressView(value: min(1.0, Double(received) / Double(total)))
                                    .tint(nil)
                            }
                            Button("Cancel", role: .destructive) {
                                localModels.cancelDownload()
                            }

                        case .preparing, .warmingNeuralEngine:
                            HStack(spacing: 8) {
                                ProgressView()
                                    .controlSize(.small)
                                Text("Preparing speech model…")
                            }

                        case .failed(let message):
                            Text(message)
                                .foregroundStyle(AppTheme.danger)
                            Button("Retry") {
                                localModels.startDownload()
                            }

                        case .ready:
                            EmptyView()
                        }
                    }
                }
            }

            PlainDivider(leading: 36)
            SetupStep(title: "Keyboard & Full Access", complete: viewModel.isKeyboardEnabled) {
                Text("In Keyboards, enable Clear Dictation and Allow Full Access. Use the globe key to switch to it once.")
                Button("Open iOS Settings") { openAppSettings() }
            }

            if viewModel.isAppleCleanupSupported {
                PlainDivider(leading: 36)
                SetupStep(title: "Text Cleanup", complete: viewModel.isCleanupReady) {
                    Text(cleanupStepSubtitle)
                    Button("Review Cleanup") { onOpenSettings() }
                }
            }

            VStack(spacing: 12) {
                Button(action: onOpenScratchpad) {
                    PlainPrimaryButtonLabel(title: viewModel.scratchpadActionTitle, icon: "keyboard")
                }
                .buttonStyle(PlainActionButtonStyle())
                Text(
                    needsKeyboardOptimization
                        ? "Open Scratchpad and switch to Clear Dictation to finish one-time ~20s model setup."
                        : "Hold Dictate while speaking or tap once for hands-free."
                )
                    .font(.footnote)
                    .foregroundStyle(AppTheme.textMuted)
                    .multilineTextAlignment(.center)
            }
            .padding(.top, 16)
        }
        .onAppear {
            viewModel.refreshLiveState()
            localModels.refreshStatus()
            localCleanup.refreshStatus()
        }
    }

    private var microphoneStepSubtitle: String {
        switch viewModel.config.provider {
        case .openAIAudio:
            "Audio is transcribed and cleaned via OpenAI using your API key."
        case .geminiAudio:
            "Audio is transcribed and cleaned via Google Gemini using your API key."
        default:
            "Audio is transcribed on your iPhone."
        }
    }

    private var cleanupStepSubtitle: String {
        if viewModel.config.provider == .localCleanup {
            return "Download Clear Local in Settings for offline English cleanup, or switch providers."
        }
        if viewModel.config.provider == .chatGPT {
            return "Connect your ChatGPT plan in Settings, or choose another provider."
        }
        if viewModel.config.provider.requiresOpenAIAPIKey {
            return "Add your OpenAI API key in Settings, or switch to Apple cleanup."
        }
        if viewModel.config.provider.isGemini {
            return "Add your Gemini API key in Settings, or switch to Apple cleanup."
        }
        return "\(viewModel.config.provider.displayName) is unavailable. You can still dictate without cleanup."
    }

    private func openAppSettings() {
        if let url = URL(string: UIApplication.openSettingsURLString) {
            openURL(url)
        }
    }
}

private struct SetupStep<Actions: View>: View {
    let title: String
    let complete: Bool
    @ViewBuilder var actions: Actions

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Image(systemName: complete ? "checkmark.circle.fill" : "circle")
                .font(.title3)
                .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
                .foregroundStyle(complete ? AppTheme.success : AppTheme.textFaint)
                .frame(width: 24)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 6) {
                Text(title)
                    .font(.headline)
                    .accessibilityValue(complete ? "Complete" : "Incomplete")
                if !complete {
                    actions
                        .font(.subheadline)
                        .foregroundStyle(AppTheme.textMuted)
                        .buttonStyle(SetupLinkStyle())
                }
            }
        }
        .padding(.vertical, 6)
    }
}

private struct SetupLinkStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.body.weight(.medium))
            .foregroundStyle(configuration.role == .destructive ? AppTheme.danger : AppTheme.accent)
            .frame(minHeight: 44)
            .opacity(configuration.isPressed ? 0.65 : 1)
    }
}

import ClearDictationKit
import SwiftUI

struct OnboardingSheetView: View {
    @Bindable var viewModel: AppViewModel
    let onOpenAPIKeys: () -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL

    var body: some View {
        NavigationStack {
            PlainPageScaffold(title: "Setup") {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Three steps to dictate in any app")
                        .font(.title3.weight(.semibold))
                        .foregroundStyle(AppTheme.textBase)
                    Text("\(viewModel.completedSetupSteps) of 3 complete.")
                        .font(.subheadline)
                        .foregroundStyle(AppTheme.textMuted)
                }
                .padding(.horizontal, 4)
                .padding(.bottom, 4)

                // Step 1: Microphone
                PlainCard {
                    VStack(alignment: .leading, spacing: 12) {
                        stepHeader(
                            number: 1,
                            title: "Microphone Access",
                            subtitle: "Required so the keyboard can capture audio without switching apps.",
                            done: viewModel.isMicGranted
                        )

                        if !viewModel.isMicGranted {
                            Button {
                                if viewModel.isMicDenied {
                                    openAppSettings()
                                } else {
                                    Task { await viewModel.requestMicrophonePermission() }
                                }
                            } label: {
                                Text(viewModel.isMicDenied ? "Open iOS Settings" : "Allow Microphone")
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(AppTheme.textContrast)
                                    .frame(maxWidth: .infinity)
                                    .frame(height: 40)
                                    .background(AppTheme.bgContrast, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(16)
                }

                // Step 2: API Keys
                PlainCard {
                    VStack(alignment: .leading, spacing: 12) {
                        stepHeader(
                            number: 2,
                            title: "API Key",
                            subtitle: apiKeySubtitle,
                            done: viewModel.areKeysConfigured
                        )

                        if !viewModel.areKeysConfigured {
                            Button {
                                onOpenAPIKeys()
                            } label: {
                                Text("Add API Key")
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(AppTheme.textContrast)
                                    .frame(maxWidth: .infinity)
                                    .frame(height: 40)
                                    .background(AppTheme.bgContrast, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(16)
                }

                // Step 3: Keyboard + Full Access
                PlainCard {
                    VStack(alignment: .leading, spacing: 12) {
                        stepHeader(
                            number: 3,
                            title: "Enable Keyboard & Full Access",
                            subtitle: "Settings → General → Keyboard → Keyboards → Add Clear Dictation, then turn on Allow Full Access.",
                            done: viewModel.isKeyboardEnabled
                        )

                        Button {
                            openAppSettings()
                        } label: {
                            Text(viewModel.isKeyboardEnabled ? "Open Keyboard Settings" : "Open iOS Settings")
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(AppTheme.textBase)
                                .frame(maxWidth: .infinity)
                                .frame(height: 40)
                                .background(AppTheme.layer02, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(16)
                }

                if viewModel.isSetupComplete {
                    Button {
                        dismiss()
                    } label: {
                        PlainPrimaryButtonLabel(title: "Done")
                    }
                    .buttonStyle(.plain)
                    .padding(.top, 4)
                }
            }
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .onAppear {
                viewModel.refreshLiveState()
            }
        }
    }

    private func stepHeader(number: Int, title: String, subtitle: String, done: Bool) -> some View {
        HStack(alignment: .top, spacing: 12) {
            ZStack {
                Circle()
                    .fill(done ? AppTheme.layer02 : AppTheme.layer01)
                    .frame(width: 26, height: 26)
                if done {
                    PlainStatusDot(color: AppTheme.success, size: 8)
                } else {
                    Text("\(number)")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(AppTheme.textMuted)
                }
            }

            VStack(alignment: .leading, spacing: 3) {
                HStack {
                    Text(title)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(AppTheme.textBase)
                    Spacer()
                    Text(done ? "Ready" : "Pending")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(done ? AppTheme.success : AppTheme.warning)
                }

                Text(subtitle)
                    .font(.footnote)
                    .foregroundStyle(AppTheme.textMuted)
            }
        }
    }

    private var apiKeySubtitle: String {
        switch viewModel.config.transcriptionEngine {
        case .groqWhisper:
            return "Groq (Whisper STT) + \(viewModel.config.provider.displayName) cleanup key."
        case .openAITranscribe:
            return "1-Key OpenAI (gpt-transcribe + \(viewModel.activeModelDisplay))."
        case .appleSpeech:
            return "On-device Apple Speech + \(viewModel.config.provider.displayName) cleanup (offline fallback built in)."
        case .cohereNano:
            return "On-device Cohere Nano + \(viewModel.config.provider.displayName) cleanup (offline fallback built in)."
        case .geminiTranscribe, .geminiNativeAudio:
            return "1-Key Google Gemini (\(viewModel.activeModelDisplay))."
        }
    }

    private func openAppSettings() {
        if let url = URL(string: UIApplication.openSettingsURLString) {
            openURL(url)
        }
    }
}

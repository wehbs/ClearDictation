import ClearDictationKit
import SwiftUI
import UIKit

struct OnboardingSheetView: View {
    @Bindable var viewModel: AppViewModel
    let onOpenSettings: () -> Void
    let onOpenScratchpad: () -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @Environment(\.colorScheme) private var colorScheme
    @State private var isRequestingMic = false

    private var palette: TactilePalette {
        TactilePalette.resolve(viewModel.config.colorway, systemScheme: colorScheme)
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    TactileOLEDContainer(palette: palette, cornerRadius: 20) {
                        VStack(spacing: 12) {
                            HStack(spacing: 6) {
                                ForEach(0..<3, id: \.self) { index in
                                    Capsule(style: .continuous)
                                        .fill(
                                            index < viewModel.completedSetupSteps
                                                ? palette.accent
                                                : Color.white.opacity(0.14)
                                        )
                                        .frame(height: 5)
                                }
                            }

                            Text(viewModel.isSetupComplete ? "READY TO RECORD" : "SETUP CHECKLIST")
                                .font(.system(size: 16, weight: .bold, design: .monospaced))
                                .tracking(1.0)
                                .foregroundStyle(.white)

                            Text(
                                viewModel.isSetupComplete
                                    ? "Switch to Clear Dictation with the Globe key in any app — no app switching required."
                                    : "Three quick steps to enable in-keyboard voice dictation across iOS."
                            )
                            .font(.footnote)
                            .foregroundStyle(Color.white.opacity(0.72))
                            .multilineTextAlignment(.center)
                        }
                        .padding(18)
                    }

                    VStack(spacing: 12) {
                        SetupStepCard(
                            number: 1,
                            title: "Microphone Access",
                            subtitle: viewModel.isMicGranted
                                ? "Ready to capture audio directly inside the keyboard."
                                : (viewModel.isMicDenied
                                    ? "Microphone permission was denied. Enable it in iOS Settings."
                                    : "Allow Clear Dictation to record your voice."),
                            statusText: viewModel.isMicGranted ? "Granted" : (viewModel.isMicDenied ? "Denied" : "Needed"),
                            statusColor: viewModel.isMicGranted ? palette.ledGreen : (viewModel.isMicDenied ? palette.ledAmber : palette.inkSecondary),
                            isDone: viewModel.isMicGranted,
                            palette: palette
                        ) {
                            if !viewModel.isMicGranted {
                                Button {
                                    if viewModel.isMicDenied {
                                        openAppSettings()
                                    } else {
                                        isRequestingMic = true
                                        Task {
                                            await viewModel.requestMicrophonePermission()
                                            isRequestingMic = false
                                        }
                                    }
                                } label: {
                                    if isRequestingMic {
                                        ProgressView()
                                            .frame(maxWidth: .infinity)
                                            .padding(.vertical, 10)
                                    } else {
                                        TactileAccentButtonLabel(
                                            title: viewModel.isMicDenied ? "Open Settings" : "Grant Microphone Access",
                                            trailingIcon: viewModel.isMicDenied ? "gear" : "mic.fill",
                                            palette: palette
                                        )
                                    }
                                }
                                .buttonStyle(TactilePressStyle())
                                .disabled(isRequestingMic)
                            }
                        }

                        SetupStepCard(
                            number: 2,
                            title: "API Keys",
                            subtitle: apiKeySubtitle,
                            statusText: viewModel.areKeysConfigured ? "Ready" : "Missing",
                            statusColor: viewModel.areKeysConfigured ? palette.ledGreen : palette.ledAmber,
                            isDone: viewModel.areKeysConfigured,
                            palette: palette
                        ) {
                            HStack(spacing: 12) {
                                switch viewModel.config.transcriptionEngine {
                                case .groqWhisper:
                                    MiniKeyPill(name: "Groq STT", isSet: viewModel.hasGroqKey, palette: palette)
                                    MiniKeyPill(name: viewModel.config.provider.displayName, isSet: viewModel.hasActiveCleanupKey, palette: palette)
                                case .openAITranscribe:
                                    MiniKeyPill(name: "OpenAI", isSet: viewModel.hasOpenAIKey, palette: palette)
                                    if viewModel.config.provider != .openAI {
                                        MiniKeyPill(name: viewModel.config.provider.displayName, isSet: viewModel.hasActiveCleanupKey, palette: palette)
                                    }
                                case .appleSpeech, .cohereNano:
                                    MiniKeyPill(name: viewModel.config.provider.displayName, isSet: viewModel.hasActiveCleanupKey, palette: palette)
                                case .geminiTranscribe, .geminiNativeAudio:
                                    MiniKeyPill(name: "Google Gemini", isSet: viewModel.hasGeminiKey, palette: palette)
                                }
                            }

                            if !viewModel.areKeysConfigured {
                                Button {
                                    onOpenSettings()
                                } label: {
                                    TactileKeycapButtonLabel(
                                        title: "Add API Keys",
                                        icon: "key.fill",
                                        palette: palette,
                                        isDark: true
                                    )
                                }
                                .buttonStyle(TactilePressStyle())
                            }
                        }

                        SetupStepCard(
                            number: 3,
                            title: "Enable Keyboard",
                            subtitle: "Settings → General → Keyboard → Keyboards → Add New Keyboard → Clear Dictation → Allow Full Access",
                            statusText: viewModel.isKeyboardEnabled ? "Enabled" : "Setup",
                            statusColor: viewModel.isKeyboardEnabled ? palette.ledGreen : palette.inkSecondary,
                            isDone: viewModel.isKeyboardEnabled,
                            palette: palette
                        ) {
                            Button {
                                openAppSettings()
                            } label: {
                                TactileKeycapButtonLabel(
                                    title: "Open iOS Settings",
                                    icon: "arrow.up.forward.app",
                                    palette: palette,
                                    isDark: false
                                )
                            }
                            .buttonStyle(TactilePressStyle())
                        }
                    }

                    if viewModel.isSetupComplete {
                        Button {
                            dismiss()
                            onOpenScratchpad()
                        } label: {
                            TactileAccentButtonLabel(
                                title: "Try Your First Dictation",
                                trailingIcon: "mic.fill",
                                palette: palette
                            )
                        }
                        .buttonStyle(TactilePressStyle())
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 14)
            }
            .background(palette.chassisGradient.ignoresSafeArea())
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") {
                        dismiss()
                    }
                    .fontWeight(.semibold)
                }
            }
            .onAppear {
                viewModel.refreshLiveState()
            }
        }
    }

    private var apiKeySubtitle: String {
        switch viewModel.config.transcriptionEngine {
        case .groqWhisper:
            return "Bring your own Groq (Whisper STT) + \(viewModel.config.provider.displayName) key. Stored in your device Keychain."
        case .openAITranscribe:
            return "1-Key OpenAI mode (gpt-transcribe + \(viewModel.activeModelDisplay)). Stored in your device Keychain."
        case .appleSpeech:
            return "On-device Apple Speech + \(viewModel.config.provider.displayName) cleanup (1 key, with offline fallback)."
        case .cohereNano:
            return "On-device Cohere Nano + \(viewModel.config.provider.displayName) cleanup (1 key, with offline fallback)."
        case .geminiTranscribe, .geminiNativeAudio:
            return "1-Key Google Gemini mode (\(viewModel.activeModelDisplay)). Stored in your device Keychain."
        }
    }

    private func openAppSettings() {
        if let url = URL(string: UIApplication.openSettingsURLString) {
            openURL(url)
        }
    }
}

private struct SetupStepCard<Content: View>: View {
    let number: Int
    let title: String
    let subtitle: String
    let statusText: String
    let statusColor: Color
    let isDone: Bool
    let palette: TactilePalette
    @ViewBuilder let content: Content

    var body: some View {
        TactileRaisedCard(palette: palette, cornerRadius: 18) {
            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .top, spacing: 12) {
                    ZStack {
                        Circle()
                            .fill(isDone ? palette.oledBackground : palette.subtleRecess)
                            .frame(width: 28, height: 28)

                        if isDone {
                            TactileLED(color: palette.ledGreen, size: 9)
                        } else {
                            Text("\(number)")
                                .font(.system(size: 12, weight: .bold, design: .monospaced))
                                .foregroundStyle(palette.inkSecondary)
                        }
                    }

                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text(title)
                                .font(.subheadline.weight(.bold))
                                .foregroundStyle(palette.inkPrimary)
                            Spacer()
                            CDStatusPill(text: statusText, color: statusColor)
                        }

                        Text(subtitle)
                            .font(.footnote)
                            .foregroundStyle(palette.inkSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }

                content
            }
            .padding(14)
        }
    }
}

private struct MiniKeyPill: View {
    let name: String
    let isSet: Bool
    let palette: TactilePalette

    var body: some View {
        HStack(spacing: 5) {
            TactileLED(color: isSet ? palette.ledGreen : palette.inkTertiary.opacity(0.45), size: 6, glowing: isSet)
            Text(name)
                .font(.system(size: 11, weight: .semibold, design: .monospaced))
                .foregroundStyle(isSet ? palette.inkPrimary : palette.inkSecondary)
        }
    }
}

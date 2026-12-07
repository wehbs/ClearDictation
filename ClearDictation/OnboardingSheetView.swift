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

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    VStack(spacing: 12) {
                        HStack(spacing: 6) {
                            ForEach(0..<3, id: \.self) { index in
                                Capsule(style: .continuous)
                                    .fill(
                                        index < viewModel.completedSetupSteps
                                            ? CDTheme.emeraldAccent(colorScheme)
                                            : Color.primary.opacity(0.12)
                                    )
                                    .frame(height: 5)
                            }
                        }

                        Text(viewModel.isSetupComplete ? "You're all set" : "Set up Clear Dictation")
                            .font(CDTheme.serif(30, weight: .regular))
                            .foregroundStyle(.primary)

                        Text(
                            viewModel.isSetupComplete
                                ? "Switch to Clear Dictation with the Globe key in any app — no app switching required."
                                : "Three quick steps to enable in-keyboard voice dictation across iOS."
                        )
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.top, 4)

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
                            statusColor: viewModel.isMicGranted ? CDTheme.emeraldAccent(colorScheme) : (viewModel.isMicDenied ? .orange : .secondary),
                            isDone: viewModel.isMicGranted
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
                                    HStack(spacing: 6) {
                                        if isRequestingMic {
                                            ProgressView().controlSize(.small)
                                        } else {
                                            Image(systemName: viewModel.isMicDenied ? "gear" : "mic.fill")
                                            Text(viewModel.isMicDenied ? "Open Settings" : "Grant Microphone Access")
                                        }
                                    }
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(CDTheme.primaryButtonForeground(colorScheme))
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 11)
                                    .background(
                                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                                            .fill(CDTheme.primaryButtonFill(colorScheme))
                                    )
                                }
                                .buttonStyle(.plain)
                                .disabled(isRequestingMic)
                            }
                        }

                        SetupStepCard(
                            number: 2,
                            title: "API Keys",
                            subtitle: "Bring your own Groq (Whisper STT) + \(viewModel.config.provider.displayName) key. Stored in your device Keychain.",
                            statusText: viewModel.areKeysConfigured ? "Ready" : "Missing",
                            statusColor: viewModel.areKeysConfigured ? CDTheme.emeraldAccent(colorScheme) : .orange,
                            isDone: viewModel.areKeysConfigured
                        ) {
                            HStack(spacing: 12) {
                                MiniKeyPill(name: "Groq STT", isSet: viewModel.hasGroqKey)
                                MiniKeyPill(name: viewModel.config.provider.displayName, isSet: viewModel.hasActiveCleanupKey)
                            }

                            if !viewModel.areKeysConfigured {
                                Button {
                                    onOpenSettings()
                                } label: {
                                    HStack(spacing: 6) {
                                        Image(systemName: "key.fill")
                                        Text("Add API Keys")
                                    }
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(.primary)
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 11)
                                    .background(
                                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                                            .fill(CDTheme.subtleSurface(colorScheme))
                                    )
                                }
                                .buttonStyle(.plain)
                            }
                        }

                        SetupStepCard(
                            number: 3,
                            title: "Enable Keyboard",
                            subtitle: "Settings → General → Keyboard → Keyboards → Add New Keyboard → Clear Dictation → Allow Full Access",
                            statusText: viewModel.isKeyboardEnabled ? "Enabled" : "Setup",
                            statusColor: viewModel.isKeyboardEnabled ? CDTheme.emeraldAccent(colorScheme) : .secondary,
                            isDone: viewModel.isKeyboardEnabled
                        ) {
                            Button {
                                openAppSettings()
                            } label: {
                                HStack(spacing: 6) {
                                    Image(systemName: "arrow.up.forward.app")
                                    Text("Open iOS Settings")
                                }
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.primary)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 11)
                                .background(
                                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                                        .fill(CDTheme.subtleSurface(colorScheme))
                                )
                            }
                            .buttonStyle(.plain)
                        }
                    }

                    if viewModel.isSetupComplete {
                        Button {
                            dismiss()
                            onOpenScratchpad()
                        } label: {
                            HStack(spacing: 6) {
                                Image(systemName: "mic.fill")
                                Text("Try Your First Dictation")
                            }
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(CDTheme.primaryButtonForeground(colorScheme))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 13)
                            .background(
                                RoundedRectangle(cornerRadius: 14, style: .continuous)
                                    .fill(CDTheme.primaryButtonFill(colorScheme))
                            )
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 18)
                .padding(.vertical, 14)
            }
            .background(CDTheme.canvasBackground(colorScheme).ignoresSafeArea())
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") {
                        dismiss()
                    }
                }
            }
            .onAppear {
                viewModel.refreshLiveState()
            }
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
    @ViewBuilder let content: Content

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 12) {
                ZStack {
                    Circle()
                        .fill(isDone ? CDTheme.emeraldAccent(colorScheme) : CDTheme.subtleSurface(colorScheme))
                        .frame(width: 28, height: 28)

                    if isDone {
                        Image(systemName: "checkmark")
                            .font(.system(size: 12, weight: .bold))
                            .foregroundStyle(.white)
                    } else {
                        Text("\(number)")
                            .font(.caption.weight(.bold))
                            .foregroundStyle(.secondary)
                    }
                }

                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text(title)
                            .font(.headline)
                            .foregroundStyle(.primary)
                        Spacer()
                        CDStatusPill(text: statusText, color: statusColor)
                    }

                    Text(subtitle)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            content
        }
        .padding(16)
        .background(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .fill(CDTheme.cardBackground(colorScheme))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .strokeBorder(CDTheme.cardBorder(colorScheme), lineWidth: 1)
        )
    }
}

private struct MiniKeyPill: View {
    let name: String
    let isSet: Bool

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: isSet ? "checkmark.circle.fill" : "circle.dashed")
            Text(name)
        }
        .font(.caption)
        .foregroundStyle(isSet ? .green : .secondary)
    }
}

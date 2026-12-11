import ClearDictationKit
import SwiftUI

struct OnboardingSheetView: View {
    let viewModel: AppViewModel
    let onOpenSettings: () -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL

    var body: some View {
        NavigationStack {
            PlainPageScaffold(title: "Set Up Keyboard") {
                VoiceTrace()
                    .frame(height: 80)
                    .padding(.vertical, 16)

                SetupStep(title: "Microphone", complete: viewModel.isMicGranted) {
                    Text("Audio is transcribed on your iPhone.")
                    Button(viewModel.isMicDenied ? "Open iOS Settings" : "Allow Microphone") {
                        if viewModel.isMicDenied { openAppSettings() }
                        else { Task { await viewModel.requestMicrophonePermission() } }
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
                        Text("\(viewModel.config.provider.displayName) is unavailable. You can still dictate without cleanup.")
                        Button("Review Cleanup") { onOpenSettings() }
                    }
                }

                VStack(spacing: 12) {
                    Button {
                        dismiss()
                        viewModel.showScratchpad()
                    } label: {
                        PlainPrimaryButtonLabel(title: "Try Scratchpad", icon: "keyboard")
                    }
                    .buttonStyle(PlainActionButtonStyle())
                    Text("Hold Dictate while speaking or tap once for hands-free.")
                        .font(.footnote)
                        .foregroundStyle(AppTheme.textMuted)
                        .multilineTextAlignment(.center)
                }
                .padding(.top, 16)
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(role: .close) { dismiss() }
                }
            }
            .onAppear { viewModel.refreshLiveState() }
        }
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
                .foregroundStyle(complete ? AppTheme.accent : AppTheme.textFaint)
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
            .foregroundStyle(AppTheme.accent)
            .frame(minHeight: 44)
            .opacity(configuration.isPressed ? 0.65 : 1)
    }
}

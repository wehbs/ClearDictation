import ClearDictationKit
import SwiftUI

struct OnboardingSheetView: View {
    @Bindable var viewModel: AppViewModel
    let onOpenSettings: () -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL

    var body: some View {
        NavigationStack {
            PlainPageScaffold(title: "Setup") {
                VStack(alignment: .leading, spacing: 6) {
                    Text(viewModel.isAppleCleanupSupported
                        ? "Three steps to dictate in any app"
                        : "Two steps to dictate in any app")
                        .font(.title3.weight(.semibold))
                        .foregroundStyle(AppTheme.textBase)
                    Text("\(viewModel.completedSetupSteps) of \(viewModel.totalSetupSteps) complete.")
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
                                    .multilineTextAlignment(.center)
                                    .foregroundStyle(AppTheme.textContrast)
                                    .padding(.horizontal, 14)
                                    .padding(.vertical, 10)
                                    .frame(maxWidth: .infinity, minHeight: 44)
                                    .background(AppTheme.bgContrast, in: RoundedRectangle(cornerRadius: AppTheme.controlRadius, style: .continuous))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(16)
                }

                // Step 2: Apple Cleanup (shown as a setup step on Apple Intelligence–compatible hardware)
                if viewModel.isAppleCleanupSupported {
                    PlainCard {
                        VStack(alignment: .leading, spacing: 12) {
                            stepHeader(
                                number: 2,
                                title: "Apple Cleanup",
                                subtitle: cleanupSubtitle,
                                done: viewModel.isCleanupReady
                            )

                            if !viewModel.isCleanupReady {
                                Button {
                                    onOpenSettings()
                                } label: {
                                    Text("Check Settings")
                                        .font(.subheadline.weight(.semibold))
                                        .multilineTextAlignment(.center)
                                        .foregroundStyle(AppTheme.textContrast)
                                        .padding(.horizontal, 14)
                                        .padding(.vertical, 10)
                                        .frame(maxWidth: .infinity, minHeight: 44)
                                        .background(AppTheme.bgContrast, in: RoundedRectangle(cornerRadius: AppTheme.controlRadius, style: .continuous))
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(16)
                    }
                }

                // Step 3 (or Step 2 on non-Apple-Intelligence devices): Keyboard + Full Access
                PlainCard {
                    VStack(alignment: .leading, spacing: 12) {
                        stepHeader(
                            number: viewModel.isAppleCleanupSupported ? 3 : 2,
                            title: "Enable Keyboard & Full Access",
                            subtitle: viewModel.isKeyboardEnabled
                                ? "Clear Dictation keyboard and Allow Full Access are verified and ready."
                                : "Go to Settings → Apps → Clear Dictation → Keyboards, turn on Clear Dictation and Allow Full Access, then switch to Clear Dictation once in the Home test box to verify.",
                            done: viewModel.isKeyboardEnabled,
                            doneLabel: "Verified"
                        )

                        Button {
                            openAppSettings()
                        } label: {
                            Text(viewModel.isKeyboardEnabled ? "Open Keyboard Settings" : "Open iOS Settings")
                                .font(.subheadline.weight(.medium))
                                .multilineTextAlignment(.center)
                                .foregroundStyle(AppTheme.textBase)
                                .padding(.horizontal, 14)
                                .padding(.vertical, 10)
                                .frame(maxWidth: .infinity, minHeight: 44)
                                .background(AppTheme.layer02, in: RoundedRectangle(cornerRadius: AppTheme.controlRadius, style: .continuous))
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(16)
                }

                if !viewModel.isAppleCleanupSupported {
                    PlainCard {
                        VStack(alignment: .leading, spacing: 4) {
                            HStack(spacing: 6) {
                                PlainStatusDot(color: AppTheme.textFaint, size: 7)
                                Text("Raw On-Device Dictation")
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(AppTheme.textBase)
                            }
                            Text("AI cleanup requires an Apple Intelligence–compatible device (iPhone 15 Pro or newer, or an Apple Silicon iPad). Clear Dictation still transcribes locally on this device.")
                                .font(.footnote)
                                .foregroundStyle(AppTheme.textMuted)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(16)
                    }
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

    private func stepHeader(
        number: Int,
        title: String,
        subtitle: String,
        done: Bool,
        doneLabel: String = "Ready"
    ) -> some View {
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
                    Text(done ? doneLabel : "Pending")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(done ? AppTheme.success : AppTheme.warning)
                        .lineLimit(1)
                }

                Text(subtitle)
                    .font(.footnote)
                    .foregroundStyle(AppTheme.textMuted)
            }
        }
        .accessibilityElement(children: .combine)
    }

    private var cleanupSubtitle: String {
        switch viewModel.config.provider {
        case .applePrivateCloud:
            return viewModel.pccAvailability.isAvailable
                ? "Apple Private Cloud is ready — built in with zero accounts or setup."
                : viewModel.pccAvailability.detailMessage(
                    fallbackToOnDevice: viewModel.config.fallbackToAppleOnDeviceCleanup
                )
        case .appleIntelligence:
            return viewModel.appleAvailability.isAvailable
                ? "Apple On-Device is ready — runs 100% offline on your device."
                : viewModel.appleAvailability.detailMessage
        case .off:
            return "Cleanup is turned off — Clear Dictation inserts on-device speech directly."
        }
    }

    private func openAppSettings() {
        if let url = URL(string: UIApplication.openSettingsURLString) {
            openURL(url)
        }
    }
}

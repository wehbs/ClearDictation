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
                                    .background(AppTheme.bgContrast, in: RoundedRectangle(cornerRadius: AppTheme.controlRadius, style: .continuous))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(16)
                }

                // Step 2: Cleanup Model / API Key
                PlainCard {
                    VStack(alignment: .leading, spacing: 12) {
                        stepHeader(
                            number: 2,
                            title: "Cleanup Model",
                            subtitle: apiKeySubtitle,
                            done: viewModel.isCleanupReady
                        )

                        if !viewModel.isCleanupReady {
                            Button {
                                onOpenAPIKeys()
                            } label: {
                                Text("Configure Cleanup Model")
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(AppTheme.textContrast)
                                    .frame(maxWidth: .infinity)
                                    .frame(height: 40)
                                    .background(AppTheme.bgContrast, in: RoundedRectangle(cornerRadius: AppTheme.controlRadius, style: .continuous))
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
                            subtitle: viewModel.isKeyboardEnabled
                                ? "Keyboard added. Verify Allow Full Access is turned on under Settings → Apps → Clear Dictation → Keyboards."
                                : "Settings → Apps → Clear Dictation → Keyboards → enable Clear Dictation and Allow Full Access.",
                            done: viewModel.isKeyboardEnabled,
                            doneLabel: "Added"
                        )

                        Button {
                            openAppSettings()
                        } label: {
                            Text(viewModel.isKeyboardEnabled ? "Verify Full Access in Settings" : "Open iOS Settings")
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(AppTheme.textBase)
                                .frame(maxWidth: .infinity)
                                .frame(height: 40)
                                .background(AppTheme.layer02, in: RoundedRectangle(cornerRadius: AppTheme.controlRadius, style: .continuous))
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(16)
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

    private var apiKeySubtitle: String {
        if viewModel.config.provider == .applePrivateCloud {
            return viewModel.pccAvailability.isAvailable
                ? "Using Apple Private Cloud (32K context) — no API key needed."
                : viewModel.pccAvailability.detailMessage
        }
        if viewModel.config.provider == .appleIntelligence {
            return viewModel.appleAvailability.isAvailable
                ? "Using Apple On-Device (~3B) — 100% offline, no API key needed."
                : viewModel.appleAvailability.detailMessage
        }
        return "Add your \(viewModel.config.provider.displayName) key, or switch to Apple Private Cloud or Apple On-Device for 0-key cleanup."
    }

    private func openAppSettings() {
        if let url = URL(string: UIApplication.openSettingsURLString) {
            openURL(url)
        }
    }
}

import ClearDictationKit
import SwiftUI
import UIKit

struct SetupAndTestView: View {
    @Bindable var viewModel: AppViewModel
    let onOpenSettingsTab: () -> Void
    let onOpenHistoryTab: () -> Void

    @Environment(\.openURL) private var openURL
    @FocusState private var isPlaygroundFocused: Bool
    @State private var didCopyPlayground = false
    @State private var isRequestingMic = false
    @State private var isChecklistExpanded = false

    private var shouldShowExpandedChecklist: Bool {
        !viewModel.isSetupComplete || isChecklistExpanded
    }

    var body: some View {
        NavigationStack {
            List {
                if let held = viewModel.heldDictation {
                    Section {
                        HeldDictationCompactBanner(
                            held: held,
                            onCopy: { viewModel.copyToClipboard(held.text) },
                            onViewHistory: onOpenHistoryTab
                        )
                    }
                }

                Section {
                    if shouldShowExpandedChecklist {
                        MicrophoneChecklistRow(
                            isGranted: viewModel.isMicGranted,
                            isDenied: viewModel.isMicDenied,
                            isRequesting: isRequestingMic,
                            onGrant: {
                                isRequestingMic = true
                                Task {
                                    await viewModel.requestMicrophonePermission()
                                    isRequestingMic = false
                                }
                            },
                            onOpenSettings: openAppSettings
                        )

                        APIKeysChecklistRow(
                            hasGroqKey: viewModel.hasGroqKey,
                            hasCleanupKey: viewModel.hasActiveCleanupKey,
                            providerName: viewModel.config.provider.displayName,
                            onConfigure: onOpenSettingsTab
                        )

                        KeyboardChecklistRow(
                            isEnabled: viewModel.isKeyboardEnabled,
                            onOpenSettings: openAppSettings
                        )
                    } else {
                        Button {
                            withAnimation(.snappy) {
                                isChecklistExpanded = true
                            }
                        } label: {
                            HStack(spacing: 12) {
                                Image(systemName: "checkmark.seal.fill")
                                    .font(.title3)
                                    .foregroundStyle(.green)

                                VStack(alignment: .leading, spacing: 2) {
                                    Text("Ready to Dictate")
                                        .font(.headline)
                                        .foregroundStyle(.primary)
                                    Text("Mic, \(viewModel.config.provider.displayName) + Groq keys, and keyboard enabled")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }

                                Spacer()

                                Image(systemName: "chevron.down")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.tertiary)
                            }
                            .padding(.vertical, 4)
                        }
                        .buttonStyle(.plain)
                    }
                } header: {
                    HStack {
                        Text("Setup Checklist")
                        Spacer()
                        if viewModel.isSetupComplete && isChecklistExpanded {
                            Button("Collapse") {
                                withAnimation(.snappy) {
                                    isChecklistExpanded = false
                                }
                            }
                            .font(.caption.weight(.semibold))
                            .textCase(nil)
                        } else {
                            Text("\(viewModel.completedSetupSteps) of 3 ready")
                                .font(.caption.weight(.medium))
                                .foregroundStyle(viewModel.isSetupComplete ? .green : .secondary)
                        }
                    }
                }

                Section {
                    VStack(alignment: .leading, spacing: 12) {
                        ZStack(alignment: .topLeading) {
                            TextEditor(text: $viewModel.playgroundText)
                                .focused($isPlaygroundFocused)
                                .frame(minHeight: 150)
                                .scrollContentBackground(.hidden)
                                .padding(8)
                                .background(
                                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                                        .fill(Color(.secondarySystemGroupedBackground))
                                )
                                .overlay(
                                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                                        .strokeBorder(
                                            isPlaygroundFocused ? Color.accentColor.opacity(0.6) : Color(.separator).opacity(0.45),
                                            lineWidth: 1
                                        )
                                )

                            if viewModel.playgroundText.isEmpty {
                                Text("Tap here, switch to Clear Dictation with the Globe key, and tap or hold to dictate…")
                                    .font(.body)
                                    .foregroundStyle(.tertiary)
                                    .padding(.horizontal, 14)
                                    .padding(.vertical, 16)
                                    .allowsHitTesting(false)
                            }
                        }

                        HStack(spacing: 10) {
                            Button {
                                viewModel.copyToClipboard(viewModel.playgroundText)
                                didCopyPlayground = true
                                Task {
                                    try? await Task.sleep(for: .seconds(1.5))
                                    didCopyPlayground = false
                                }
                            } label: {
                                HStack(spacing: 6) {
                                    Image(systemName: didCopyPlayground ? "checkmark" : "doc.on.doc")
                                    Text(didCopyPlayground ? "Copied" : "Copy")
                                }
                                .frame(maxWidth: .infinity)
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(didCopyPlayground ? .green : .accentColor)
                            .disabled(viewModel.playgroundText.isEmpty)

                            Button(role: .destructive) {
                                viewModel.playgroundText = ""
                            } label: {
                                HStack(spacing: 6) {
                                    Image(systemName: "trash")
                                    Text("Clear")
                                }
                                .frame(maxWidth: .infinity)
                            }
                            .buttonStyle(.bordered)
                            .disabled(viewModel.playgroundText.isEmpty)
                        }
                    }
                    .listRowInsets(EdgeInsets(top: 12, leading: 16, bottom: 12, trailing: 16))
                    .listRowBackground(Color.clear)
                } header: {
                    Text("Live Keyboard Playground")
                } footer: {
                    Text("Tap the mic button for hands-free dictation, or press and hold for push-to-talk.")
                }
            }
            .scrollDismissesKeyboard(.interactively)
            .navigationTitle("Clear Dictation")
            .toolbar {
                if isPlaygroundFocused {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button("Done") {
                            isPlaygroundFocused = false
                        }
                        .fontWeight(.semibold)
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

private struct MicrophoneChecklistRow: View {
    let isGranted: Bool
    let isDenied: Bool
    let isRequesting: Bool
    let onGrant: () -> Void
    let onOpenSettings: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: isGranted ? "checkmark.circle.fill" : (isDenied ? "exclamationmark.triangle.fill" : "mic.circle"))
                    .font(.title3)
                    .foregroundStyle(isGranted ? .green : (isDenied ? .orange : .accentColor))

                VStack(alignment: .leading, spacing: 3) {
                    HStack {
                        Text("1. Microphone Access")
                            .font(.headline)
                        Spacer()
                        StatusPill(
                            text: isGranted ? "Granted" : (isDenied ? "Denied" : "Needed"),
                            color: isGranted ? .green : (isDenied ? .orange : .secondary)
                        )
                    }

                    Text(
                        isGranted
                            ? "Ready to capture audio for dictation."
                            : (isDenied
                                ? "Microphone access was denied. Enable it in Settings to dictate."
                                : "Grant microphone permission so Clear Dictation can record your voice.")
                    )
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                }
            }

            if !isGranted {
                if isDenied {
                    Button {
                        onOpenSettings()
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "gear")
                            Text("Open Settings")
                        }
                        .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                } else {
                    Button {
                        onGrant()
                    } label: {
                        if isRequesting {
                            ProgressView()
                                .frame(maxWidth: .infinity)
                        } else {
                            HStack(spacing: 6) {
                                Image(systemName: "mic.fill")
                                Text("Grant Microphone Access")
                            }
                            .frame(maxWidth: .infinity)
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(isRequesting)
                }
            }
        }
        .padding(.vertical, 4)
    }
}

private struct APIKeysChecklistRow: View {
    let hasGroqKey: Bool
    let hasCleanupKey: Bool
    let providerName: String
    let onConfigure: () -> Void

    private var isReady: Bool {
        hasGroqKey && hasCleanupKey
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: isReady ? "checkmark.circle.fill" : "key.fill")
                    .font(.title3)
                    .foregroundStyle(isReady ? .green : .accentColor)

                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text("2. API Keys")
                            .font(.headline)
                        Spacer()
                        StatusPill(
                            text: isReady ? "Ready" : "Missing",
                            color: isReady ? .green : .orange
                        )
                    }

                    HStack(spacing: 8) {
                        KeyBadge(name: "Groq STT", isSet: hasGroqKey)
                        KeyBadge(name: providerName, isSet: hasCleanupKey)
                    }
                    .padding(.top, 2)
                }
            }

            if !isReady {
                Button {
                    onConfigure()
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "slider.horizontal.3")
                        Text("Configure API Keys")
                    }
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
        }
        .padding(.vertical, 4)
    }
}

private struct KeyboardChecklistRow: View {
    let isEnabled: Bool
    let onOpenSettings: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: isEnabled ? "checkmark.circle.fill" : "keyboard")
                    .font(.title3)
                    .foregroundStyle(isEnabled ? .green : .accentColor)

                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text("3. Enable Keyboard")
                            .font(.headline)
                        Spacer()
                        StatusPill(
                            text: isEnabled ? "Enabled" : "Setup",
                            color: isEnabled ? .green : .secondary
                        )
                    }

                    Text("Settings → General → Keyboard → Keyboards → Add New Keyboard → Clear Dictation → Allow Full Access")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            Button {
                onOpenSettings()
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "arrow.up.forward.app")
                    Text("Open Settings")
                }
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
        }
        .padding(.vertical, 4)
    }
}

private struct HeldDictationCompactBanner: View {
    let held: HeldDictation
    let onCopy: () -> Void
    let onViewHistory: () -> Void
    @State private var copied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                HStack(spacing: 6) {
                    Image(systemName: "tray.full.fill")
                    Text("Held Dictation Ready")
                }
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(Color.accentColor)
                Spacer()
                Button("View") {
                    onViewHistory()
                }
                .font(.caption.weight(.semibold))
            }

            Text(held.text)
                .font(.subheadline)
                .lineLimit(2)

            Button {
                onCopy()
                copied = true
                Task {
                    try? await Task.sleep(for: .seconds(1.5))
                    copied = false
                }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: copied ? "checkmark" : "doc.on.doc")
                    Text(copied ? "Copied to Clipboard" : "Copy Held Text")
                }
                .font(.caption.weight(.semibold))
            }
            .buttonStyle(.borderedProminent)
            .tint(copied ? .green : .accentColor)
            .controlSize(.small)
        }
        .padding(.vertical, 4)
    }
}

private struct StatusPill: View {
    let text: String
    let color: Color

    var body: some View {
        Text(text)
            .font(.caption2.weight(.semibold))
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(color.opacity(0.14), in: Capsule())
            .foregroundStyle(color)
    }
}

private struct KeyBadge: View {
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

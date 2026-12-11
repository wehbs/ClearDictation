import ClearDictationKit
import SwiftUI

struct HomeView: View {
    @Bindable var viewModel: AppViewModel

    @Environment(\.openURL) private var openURL
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var localModels = CohereNanoDownloadManager.shared
    @FocusState private var isQuickFieldFocused: Bool

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                headerRow

                quickTestCard

                if let held = viewModel.heldDictation {
                    heldDictationCard(held)
                }

                if localModels.isBusy || localModels.isFailed {
                    modelStatusCard
                }

                // Core navigation pages.
                PlainCard {
                    NavigationLink(value: AppRoute.settings) {
                        PlainLinkRow(
                            title: "Settings",
                            icon: "slider.horizontal.3",
                            badgeColor: settingsStatus?.color,
                            statusText: settingsStatus?.text
                        )
                    }
                    .buttonStyle(PlainRowButtonStyle())

                    PlainDivider(leading: 52)

                    NavigationLink(value: AppRoute.dictionary) {
                        PlainLinkRow(
                            title: "Dictionary",
                            icon: "text.book.closed"
                        )
                    }
                    .buttonStyle(PlainRowButtonStyle())

                    PlainDivider(leading: 52)

                    NavigationLink(value: AppRoute.snippets) {
                        PlainLinkRow(
                            title: "Snippets",
                            icon: "text.quote"
                        )
                    }
                    .buttonStyle(PlainRowButtonStyle())

                    PlainDivider(leading: 52)

                    NavigationLink(value: AppRoute.history) {
                        PlainLinkRow(
                            title: "History",
                            icon: "clock"
                        )
                    }
                    .buttonStyle(PlainRowButtonStyle())
                }

                // System Settings deep link (setup checklist lives in header pill & Settings › About).
                PlainCard {
                    Button {
                        if let url = URL(string: UIApplication.openSettingsURLString) {
                            openURL(url)
                        }
                    } label: {
                        PlainLinkRow(
                            title: "iOS Settings",
                            icon: "gearshape",
                            trailingIcon: "arrow.up.right"
                        )
                    }
                    .buttonStyle(PlainRowButtonStyle())
                }
            }
            .frame(maxWidth: AppTheme.maxColumnWidth, alignment: .leading)
            .padding(.horizontal, AppTheme.pageMargin)
            .padding(.top, 14)
            .padding(.bottom, 28)
            .frame(maxWidth: .infinity)
        }
        .scrollBounceBehavior(.basedOnSize)
        .scrollDismissesKeyboard(.interactively)
        .background(AppTheme.bgDeep.ignoresSafeArea())
        .toolbar(.hidden, for: .navigationBar)
        .onAppear {
            viewModel.refreshLiveState()
            localModels.refreshStatus()
        }
    }

    // MARK: - Header Row

    @ViewBuilder
    private var headerRow: some View {
        if dynamicTypeSize.isAccessibilitySize {
            VStack(alignment: .leading, spacing: 8) {
                brandHeading
                setupStatusButton
            }
        } else {
            HStack(alignment: .center, spacing: 10) {
                brandHeading
                Spacer(minLength: 8)
                setupStatusButton
            }
        }
    }

    private var brandHeading: some View {
        HStack(alignment: .center, spacing: 9) {
            ClearDictationMark(color: AppTheme.textBase)

            Text("Clear Dictation")
                .font(.title3.weight(.semibold))
                .tracking(-0.2)
                .foregroundStyle(AppTheme.textBase)
        }
    }

    private var setupStatusButton: some View {
        Button {
            viewModel.isOnboardingPresented = true
        } label: {
            HStack(spacing: 6) {
                PlainStatusDot(
                    color: viewModel.isSetupComplete ? AppTheme.success : AppTheme.warning,
                    size: 7
                )
                Text(viewModel.isSetupComplete ? "Ready" : "Finish Setup")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(viewModel.isSetupComplete ? AppTheme.textMuted : AppTheme.textBase)
                if !viewModel.isSetupComplete {
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(AppTheme.textFaint)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .background(
                viewModel.isSetupComplete ? Color.clear : AppTheme.layer01,
                in: Capsule()
            )
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(PlainActionButtonStyle())
        .accessibilityLabel(viewModel.isSetupComplete ? "Setup Ready" : "Finish Setup")
        .accessibilityHint("Opens setup checklist")
    }

    // MARK: - Inline Quick Dictation Test Area

    private var quickTestCard: some View {
        PlainCard {
            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .top, spacing: 8) {
                    ZStack(alignment: .topLeading) {
                        if viewModel.playgroundText.isEmpty {
                            Text("Tap here and switch to Clear Dictation to test…")
                                .font(.body)
                                .foregroundStyle(AppTheme.textFaint)
                                .fixedSize(horizontal: false, vertical: true)
                                .allowsHitTesting(false)
                                .accessibilityHidden(true)
                        }

                        TextField(
                            "",
                            text: $viewModel.playgroundText,
                            axis: .vertical
                        )
                        .font(.body)
                        .foregroundStyle(AppTheme.textBase)
                        .lineLimit(2...6)
                        .focused($isQuickFieldFocused)
                        .accessibilityLabel("Quick dictation test")
                        .accessibilityHint("Tap here and switch to Clear Dictation to test")
                    }
                    .frame(maxWidth: .infinity, alignment: .topLeading)
                    .contentShape(Rectangle())
                    .onTapGesture {
                        isQuickFieldFocused = true
                    }

                    NavigationLink(value: AppRoute.scratchpad) {
                        Image(systemName: "arrow.up.left.and.arrow.down.right")
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(AppTheme.textFaint)
                            .frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(PlainActionButtonStyle())
                    .padding(.top, -10)
                    .padding(.trailing, -10)
                    .accessibilityLabel("Open Voice Scratchpad")
                }

                if viewModel.playgroundText.isEmpty && !isQuickFieldFocused {
                    Text("Hold Dictate to speak, or tap once for hands-free.")
                        .font(.caption)
                        .foregroundStyle(AppTheme.textFaint)
                }

                if !viewModel.playgroundText.isEmpty || isQuickFieldFocused {
                    HStack(spacing: 12) {
                        if isQuickFieldFocused {
                            Button {
                                isQuickFieldFocused = false
                            } label: {
                                Text("Done")
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(AppTheme.textBase)
                                    .padding(.horizontal, 4)
                                    .frame(minWidth: 44, minHeight: 44, alignment: .leading)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(PlainActionButtonStyle())
                        }

                        Spacer()

                        if !viewModel.playgroundText.isEmpty {
                            Button {
                                viewModel.playgroundText = ""
                            } label: {
                                Text("Clear")
                                    .font(.subheadline.weight(.medium))
                                    .foregroundStyle(AppTheme.textMuted)
                                    .padding(.horizontal, 6)
                                    .frame(minWidth: 44, minHeight: 44)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(PlainActionButtonStyle())

                            Button {
                                viewModel.copyToClipboard(viewModel.playgroundText, toast: "Copied")
                            } label: {
                                Text("Copy")
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(AppTheme.textContrast)
                                    .padding(.horizontal, 14)
                                    .padding(.vertical, 8)
                                    .background(AppTheme.bgContrast, in: Capsule())
                                    .frame(minHeight: 44)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(PlainActionButtonStyle())
                        }
                    }
                }
            }
            .padding(16)
        }
    }

    // MARK: - Held Dictation Recovery Card

    private func heldDictationCard(_ held: HeldDictation) -> some View {
        PlainCard {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 6) {
                    PlainStatusDot(color: AppTheme.warning, size: 7)
                    Text("Held Dictation")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(AppTheme.textBase)
                    Spacer()
                    Text(held.createdAt, style: .relative)
                        .font(.caption)
                        .foregroundStyle(AppTheme.textFaint)
                }

                Text(held.text)
                    .font(.subheadline)
                    .foregroundStyle(AppTheme.textBase)
                    .lineLimit(4)

                let buttons = Group {
                    Button {
                        viewModel.copyToClipboard(held.text, toast: "Copied")
                        viewModel.clearHeldDictation()
                    } label: {
                        Text("Copy & Dismiss")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(AppTheme.textContrast)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 8)
                            .background(AppTheme.bgContrast, in: Capsule())
                            .frame(minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(PlainActionButtonStyle())

                    Button {
                        viewModel.clearHeldDictation()
                    } label: {
                        Text("Dismiss")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(AppTheme.textMuted)
                            .padding(.horizontal, 8)
                            .frame(minWidth: 44, minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(PlainActionButtonStyle())
                }

                if dynamicTypeSize.isAccessibilitySize {
                    VStack(alignment: .leading, spacing: 6) { buttons }
                } else {
                    HStack(spacing: 12) { buttons }
                }
            }
            .padding(16)
        }
    }

    // MARK: - On-Device Model Progress Banner

    private var modelStatusCard: some View {
        NavigationLink(value: AppRoute.settings) {
            PlainCard {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 8) {
                        if localModels.isFailed {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(AppTheme.danger)
                                .accessibilityHidden(true)
                        } else {
                            ProgressView()
                                .controlSize(.small)
                        }

                        Text("Cohere Transcribe 2.0 Nano")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(AppTheme.textBase)

                        Spacer()

                        Image(systemName: "chevron.right")
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(AppTheme.textFaint)
                            .accessibilityHidden(true)
                    }

                    Text(modelCardSubtitle)
                        .font(.footnote)
                        .foregroundStyle(localModels.isFailed ? AppTheme.danger : AppTheme.textMuted)

                    if case .downloading(let received, let total) = localModels.state, total > 0 {
                        ProgressView(value: min(1.0, Double(received) / Double(total)))
                            .tint(AppTheme.bgContrast)
                    }
                }
                .padding(16)
            }
        }
        .buttonStyle(PlainRowButtonStyle())
    }

    private var modelCardSubtitle: String {
        switch localModels.state {
        case .notInstalled:
            return "Download 418 MB in Settings for enhanced on-device speech."
        case .downloading(let received, let total):
            let got = ByteCountFormatter.string(fromByteCount: received, countStyle: .file)
            let exp = ByteCountFormatter.string(fromByteCount: total, countStyle: .file)
            return "Downloading \(got) of \(exp)…"
        case .preparing:
            return "Preparing speech model…"
        case .warmingNeuralEngine:
            return "Optimizing for this iPhone (one-time)…"
        case .ready:
            return "Ready in keyboard."
        case .failed(let message):
            return message
        }
    }

    // MARK: - Status Helpers

    private var settingsStatus: (color: Color?, text: String)? {
        if viewModel.needsCleanupAttention {
            return (AppTheme.warning, "Check Cleanup")
        }
        if needsCohereDownload {
            return (nil, "Download Model")
        }
        return nil
    }

    private var needsCohereDownload: Bool {
        viewModel.config.transcriptionEngine == .cohereNano
            && localModels.isKeyboardHardwareEligible
            && !localModels.isInstalled
            && !localModels.isBusy
    }
}

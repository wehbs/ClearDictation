import ClearDictationKit
import SwiftUI

struct HomeView: View {
    @Bindable var viewModel: AppViewModel

    @Environment(\.openURL) private var openURL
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

                // Main 4 navigation pages (mirroring Hex's 4-row home list).
                PlainCard {
                    NavigationLink(value: AppRoute.dictation) {
                        PlainLinkRow(
                            title: "Dictation",
                            subtitle: dictationSummary,
                            subtitleColor: needsCohereDownload ? AppTheme.warning : AppTheme.textMuted,
                            icon: "waveform"
                        )
                    }
                    .buttonStyle(.plain)

                    PlainDivider(leading: 52)

                    NavigationLink(value: AppRoute.dictionary) {
                        PlainLinkRow(
                            title: "Dictionary",
                            subtitle: dictionarySummary,
                            icon: "text.book.closed"
                        )
                    }
                    .buttonStyle(.plain)

                    PlainDivider(leading: 52)

                    NavigationLink(value: AppRoute.apiKeys) {
                        PlainLinkRow(
                            title: "Cleanup",
                            subtitle: apiSummary,
                            subtitleColor: viewModel.isCleanupReady ? AppTheme.textMuted : AppTheme.warning,
                            icon: "sparkles"
                        )
                    }
                    .buttonStyle(.plain)

                    PlainDivider(leading: 52)

                    NavigationLink(value: AppRoute.history) {
                        PlainLinkRow(
                            title: "History & Privacy",
                            subtitle: historySummary,
                            icon: "clock"
                        )
                    }
                    .buttonStyle(.plain)
                }

                // Utility rows matching Hex's secondary card.
                PlainCard {
                    NavigationLink(value: AppRoute.scratchpad) {
                        PlainLinkRow(
                            title: "Voice Scratchpad",
                            icon: "square.and.pencil"
                        )
                    }
                    .buttonStyle(.plain)

                    PlainDivider(leading: 52)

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
                    .buttonStyle(.plain)

                    PlainDivider(leading: 52)

                    Button {
                        viewModel.isOnboardingPresented = true
                    } label: {
                        PlainLinkRow(
                            title: "Run setup again",
                            icon: "arrow.counterclockwise"
                        )
                    }
                    .buttonStyle(.plain)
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

    // MARK: - Header Row (Hex-style brand mark + right status pill)

    private var headerRow: some View {
        HStack(alignment: .center, spacing: 9) {
            ClearDictationMark(size: 20, color: AppTheme.textBase)

            Text("Clear Dictation")
                .font(.title3.weight(.semibold))
                .tracking(-0.2)
                .foregroundStyle(AppTheme.textBase)

            Spacer()

            Button {
                viewModel.isOnboardingPresented = true
            } label: {
                HStack(spacing: 6) {
                    PlainStatusDot(
                        color: viewModel.isSetupComplete ? AppTheme.success : AppTheme.warning,
                        size: 7
                    )
                    Text(viewModel.isSetupComplete ? "Ready" : "Finish setup")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(viewModel.isSetupComplete ? AppTheme.textMuted : AppTheme.textBase)
                    if !viewModel.isSetupComplete {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(AppTheme.textFaint)
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(
                    viewModel.isSetupComplete ? Color.clear : AppTheme.layer01,
                    in: Capsule()
                )
            }
            .buttonStyle(.plain)
            .accessibilityLabel(viewModel.isSetupComplete ? "Setup ready" : "Finish setup")
            .accessibilityHint("Opens setup checklist")
        }
    }

    // MARK: - Inline Quick Dictation Test Area

    private var quickTestCard: some View {
        PlainCard {
            VStack(alignment: .leading, spacing: 10) {
                TextField(
                    "",
                    text: $viewModel.playgroundText,
                    prompt: Text("Tap here and switch to Clear Dictation to test…")
                        .foregroundStyle(AppTheme.textFaint),
                    axis: .vertical
                )
                .font(.body)
                .foregroundStyle(AppTheme.textBase)
                .lineLimit(2...6)
                .focused($isQuickFieldFocused)
                .accessibilityLabel("Quick dictation test")

                if !viewModel.playgroundText.isEmpty || isQuickFieldFocused {
                    HStack(spacing: 12) {
                        if isQuickFieldFocused {
                            Button {
                                isQuickFieldFocused = false
                            } label: {
                                Text("Done")
                                    .font(.footnote.weight(.semibold))
                                    .foregroundStyle(AppTheme.textBase)
                                    .padding(.vertical, 5)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }

                        Spacer()

                        if !viewModel.playgroundText.isEmpty {
                            Button {
                                viewModel.playgroundText = ""
                            } label: {
                                Text("Clear")
                                    .font(.footnote.weight(.medium))
                                    .foregroundStyle(AppTheme.textMuted)
                                    .padding(.vertical, 5)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)

                            Button {
                                viewModel.copyToClipboard(viewModel.playgroundText, toast: "Copied")
                            } label: {
                                Text("Copy")
                                    .font(.footnote.weight(.semibold))
                                    .foregroundStyle(AppTheme.textContrast)
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 6)
                                    .background(AppTheme.bgContrast, in: Capsule())
                            }
                            .buttonStyle(.plain)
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
                    Text("Held dictation")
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

                HStack(spacing: 12) {
                    Button {
                        viewModel.copyToClipboard(held.text, toast: "Copied")
                        viewModel.clearHeldDictation()
                    } label: {
                        Text("Copy & dismiss")
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(AppTheme.textContrast)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .background(AppTheme.bgContrast, in: Capsule())
                    }
                    .buttonStyle(.plain)

                    Button {
                        viewModel.clearHeldDictation()
                    } label: {
                        Text("Dismiss")
                            .font(.footnote.weight(.medium))
                            .foregroundStyle(AppTheme.textMuted)
                            .padding(.vertical, 6)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(16)
        }
    }

    // MARK: - On-Device Model Progress Banner

    private var modelStatusCard: some View {
        NavigationLink(value: AppRoute.dictation) {
            PlainCard {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 8) {
                        if localModels.isFailed {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(AppTheme.danger)
                        } else {
                            ProgressView()
                                .controlSize(.small)
                        }

                        Text("Cohere Transcribe 2.0 Nano")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(AppTheme.textBase)

                        Spacer()

                        Image(systemName: "chevron.right")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(AppTheme.textFaint)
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
        .buttonStyle(.plain)
    }

    private var modelCardSubtitle: String {
        switch localModels.state {
        case .notInstalled:
            return "Download 418 MB in Dictation settings to run locally on Neural Engine."
        case .downloading(let received, let total):
            let got = ByteCountFormatter.string(fromByteCount: received, countStyle: .file)
            let exp = ByteCountFormatter.string(fromByteCount: total, countStyle: .file)
            return "Downloading \(got) of \(exp)…"
        case .preparing:
            return "Verifying SHA-256 & compiling Core ML…"
        case .warmingNeuralEngine:
            return "Optimizing for Apple Neural Engine (one-time)…"
        case .ready:
            return "Ready in keyboard."
        case .failed(let message):
            return message
        }
    }

    // MARK: - Row Summaries

    private var needsCohereDownload: Bool {
        viewModel.config.transcriptionEngine == .cohereNano
            && !localModels.isInstalled
            && !localModels.isBusy
    }

    private var dictationSummary: String {
        if needsCohereDownload {
            return "\(viewModel.config.transcriptionEngine.shortName) · Download needed"
        }
        return "\(viewModel.config.transcriptionEngine.shortName) · \(viewModel.activeStyleDisplay)"
    }

    private var dictionarySummary: String {
        let total = viewModel.config.totalVocabularyCount
        let dictCount = 1 + viewModel.config.customDictionaries.count
        let termLabel = total == 1 ? "1 term" : "\(total) terms"
        if dictCount > 1 {
            return "\(termLabel) · \(dictCount) dictionaries"
        }
        return termLabel
    }

    private var apiSummary: String {
        if viewModel.config.provider == .applePrivateCloud {
            return viewModel.pccAvailability.isAvailable
                ? "Apple Private Cloud · Built-in"
                : "Apple Private Cloud · \(viewModel.pccAvailability.shortStatus)"
        }
        if viewModel.config.provider == .appleIntelligence {
            return viewModel.appleAvailability.isAvailable
                ? "Apple On-Device · Built-in"
                : "Apple On-Device · \(viewModel.appleAvailability.shortStatus)"
        }
        if !viewModel.areKeysConfigured {
            return "Add API key"
        }
        return "\(viewModel.config.provider.displayName) · \(viewModel.activeModelDisplay)"
    }

    private var historySummary: String {
        let count = viewModel.history.count
        if count == 0 { return "No recordings yet" }
        return count == 1 ? "1 recording" : "\(count) recordings"
    }
}

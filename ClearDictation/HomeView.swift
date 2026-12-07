import ClearDictationKit
import SwiftUI

struct HomeView: View {
    @Bindable var viewModel: AppViewModel

    @Environment(\.colorScheme) private var colorScheme
    @State private var searchText = ""
    @State private var selectedItem: DictationHistoryItem?
    @State private var showClearHistoryConfirmation = false

    private var filteredHistory: [DictationHistoryItem] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return viewModel.history }
        return viewModel.history.filter {
            $0.cleanedText.localizedCaseInsensitiveContains(query)
                || $0.rawTranscript.localizedCaseInsensitiveContains(query)
        }
    }

    private var groupedHistory: [(title: String, items: [DictationHistoryItem])] {
        let calendar = Calendar.current
        var buckets: [(key: Date, title: String, items: [DictationHistoryItem])] = []
        var indexByDay: [Date: Int] = [:]

        for item in filteredHistory {
            let dayStart = calendar.startOfDay(for: item.createdAt)
            if let idx = indexByDay[dayStart] {
                buckets[idx].items.append(item)
            } else {
                let title: String
                if calendar.isDateInToday(item.createdAt) {
                    title = "Today"
                } else if calendar.isDateInYesterday(item.createdAt) {
                    title = "Yesterday"
                } else {
                    title = item.createdAt.formatted(.dateTime.month(.abbreviated).day())
                }
                indexByDay[dayStart] = buckets.count
                buckets.append((key: dayStart, title: title, items: [item]))
            }
        }
        return buckets.map { ($0.title, $0.items) }
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 20) {
                    heroCard

                    if let held = viewModel.heldDictation {
                        heldDictationCard(held)
                    }

                    if !viewModel.isSetupComplete && !viewModel.history.isEmpty {
                        compactSetupBanner
                    }

                    if !viewModel.history.isEmpty {
                        if groupedHistory.isEmpty {
                            Text("No dictations match \"\(searchText)\".")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity, alignment: .center)
                                .padding(.vertical, 32)
                        } else {
                            ForEach(groupedHistory, id: \.title) { group in
                                VStack(alignment: .leading, spacing: 10) {
                                    Text(group.title)
                                        .font(.subheadline.weight(.medium))
                                        .foregroundStyle(.secondary)
                                        .padding(.horizontal, 4)

                                    VStack(spacing: 0) {
                                        ForEach(Array(group.items.enumerated()), id: \.element.id) { index, item in
                                            DictationFeedRow(
                                                item: item,
                                                onTap: { selectedItem = item },
                                                onCopy: { viewModel.copyToClipboard(item.cleanedText) }
                                            )

                                            if index < group.items.count - 1 {
                                                Divider()
                                                    .padding(.leading, 16)
                                            }
                                        }
                                    }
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
                        }
                    } else if viewModel.isSetupComplete {
                        emptyFeedPlaceholder
                    }
                }
                .padding(.horizontal, 18)
                .padding(.top, 8)
                .padding(.bottom, 28)
            }
            .background(CDTheme.canvasBackground(colorScheme).ignoresSafeArea())
            .refreshable {
                viewModel.refreshLiveState()
            }
            .modifier(ConditionalSearchableModifier(isEnabled: !viewModel.history.isEmpty, text: $searchText, prompt: "Search dictations"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .principal) {
                    HStack(spacing: 6) {
                        Image(systemName: "waveform")
                            .font(.system(size: 14, weight: .bold))
                            .foregroundStyle(CDTheme.emeraldAccent(colorScheme))
                        Text("Clear Dictation")
                            .font(.system(size: 17, weight: .semibold))
                    }
                }

                ToolbarItem(placement: .topBarLeading) {
                    if !viewModel.history.isEmpty {
                        Menu {
                            Button {
                                viewModel.isOnboardingPresented = true
                            } label: {
                                Label("Setup Checklist", systemImage: "checklist")
                            }

                            Divider()

                            Button(role: .destructive) {
                                showClearHistoryConfirmation = true
                            } label: {
                                Label("Clear History", systemImage: "trash")
                            }
                        } label: {
                            Image(systemName: "ellipsis.circle")
                                .font(.system(size: 16, weight: .medium))
                        }
                        .accessibilityLabel("More options")
                    }
                }

                ToolbarItem(placement: .topBarTrailing) {
                    CDSettingsGearButton(showIndicator: !viewModel.areKeysConfigured) {
                        viewModel.isSettingsPresented = true
                    }
                }
            }
            .sheet(item: $selectedItem) { item in
                DictationDetailSheet(
                    item: item,
                    onCopyCleaned: { viewModel.copyToClipboard(item.cleanedText) },
                    onCopyRaw: { viewModel.copyToClipboard(item.rawTranscript, toast: "Raw transcript copied") },
                    onDelete: {
                        viewModel.deleteHistoryItem(item)
                        selectedItem = nil
                    }
                )
            }
            .confirmationDialog(
                "Clear Dictation History?",
                isPresented: $showClearHistoryConfirmation,
                titleVisibility: .visible
            ) {
                Button("Clear All History", role: .destructive) {
                    viewModel.clearHistory()
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("This permanently deletes all saved dictation transcripts and timing metrics.")
            }
            .onAppear {
                viewModel.refreshLiveState()
            }
        }
    }

    // MARK: - Hero Card

    @ViewBuilder
    private var heroCard: some View {
        if !viewModel.isSetupComplete && viewModel.history.isEmpty {
            VStack(spacing: 16) {
                HStack(spacing: 6) {
                    ForEach(0..<3, id: \.self) { step in
                        Capsule(style: .continuous)
                            .fill(
                                step < viewModel.completedSetupSteps
                                    ? CDTheme.emeraldAccent(colorScheme)
                                    : Color.primary.opacity(0.12)
                            )
                            .frame(height: 4)
                    }
                }
                .padding(.horizontal, 12)

                VStack(spacing: 8) {
                    Text("Speak cleanly\nin any app")
                        .font(CDTheme.serif(32, weight: .regular))
                        .multilineTextAlignment(.center)
                        .foregroundStyle(.primary)

                    Text("No app switching. Powered by your own Groq & AI keys.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }

                Button {
                    viewModel.isOnboardingPresented = true
                } label: {
                    HStack(spacing: 8) {
                        Text("Finish Setup (\(viewModel.completedSetupSteps) of 3)")
                            .font(.subheadline.weight(.semibold))
                        Image(systemName: "arrow.right")
                            .font(.caption.weight(.bold))
                    }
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
            .padding(22)
            .frame(maxWidth: .infinity)
            .background(
                RoundedRectangle(cornerRadius: 24, style: .continuous)
                    .fill(CDTheme.cardBackground(colorScheme))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 24, style: .continuous)
                    .strokeBorder(CDTheme.cardBorder(colorScheme), lineWidth: 1)
            )
        } else {
            VStack(spacing: 14) {
                VStack(spacing: 4) {
                    Text("\(viewModel.totalWordsDictated.formatted()) words")
                        .font(CDTheme.serif(42, weight: .regular))
                        .foregroundStyle(CDTheme.emeraldAccent(colorScheme))
                        .contentTransition(.numericText())

                    Text(
                        viewModel.history.isEmpty
                            ? "ready whenever you tap the mic"
                            : "dictated across \(viewModel.history.count) \(viewModel.history.count == 1 ? "session" : "sessions")"
                    )
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                }

                HStack(spacing: 8) {
                    StatChip(
                        icon: "sparkles",
                        text: viewModel.config.model
                    )

                    if let avg = viewModel.averageLatencySeconds {
                        StatChip(
                            icon: "bolt.fill",
                            text: String(format: "%.1fs avg", avg)
                        )
                    } else {
                        StatChip(
                            icon: "textformat",
                            text: viewModel.activeStyleLabel
                        )
                    }
                }

                if viewModel.history.isEmpty {
                    Button {
                        viewModel.selectedTab = .scratchpad
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "mic.fill")
                                .font(.caption.weight(.semibold))
                            Text("Try in Scratchpad")
                                .font(.subheadline.weight(.semibold))
                        }
                        .foregroundStyle(CDTheme.primaryButtonForeground(colorScheme))
                        .padding(.horizontal, 20)
                        .padding(.vertical, 10)
                        .background(
                            Capsule(style: .continuous)
                                .fill(CDTheme.primaryButtonFill(colorScheme))
                        )
                    }
                    .buttonStyle(.plain)
                    .padding(.top, 2)
                }
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 26)
            .frame(maxWidth: .infinity)
            .background(
                RoundedRectangle(cornerRadius: 24, style: .continuous)
                    .fill(CDTheme.cardBackground(colorScheme))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 24, style: .continuous)
                    .strokeBorder(CDTheme.cardBorder(colorScheme), lineWidth: 1)
            )
        }
    }

    private var compactSetupBanner: some View {
        Button {
            viewModel.isOnboardingPresented = true
        } label: {
            HStack(spacing: 12) {
                Image(systemName: "exclamationmark.circle.fill")
                    .font(.title3)
                    .foregroundStyle(.orange)

                VStack(alignment: .leading, spacing: 2) {
                    Text("Complete Setup (\(viewModel.completedSetupSteps)/3)")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                    Text("Tap to check microphone, API keys, and keyboard access.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Spacer()

                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.tertiary)
            }
            .padding(14)
            .background(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(CDTheme.cardBackground(colorScheme))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .strokeBorder(Color.orange.opacity(0.35), lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
    }

    private func heldDictationCard(_ held: HeldDictation) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                HStack(spacing: 6) {
                    Image(systemName: "tray.full.fill")
                    Text("Held Dictation")
                }
                .font(.caption.weight(.semibold))
                .foregroundStyle(CDTheme.emeraldAccent(colorScheme))

                Spacer()

                Text(held.createdAt, style: .relative)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }

            Text(held.text)
                .font(.body)
                .foregroundStyle(.primary)
                .textSelection(.enabled)

            HStack(spacing: 10) {
                Button {
                    viewModel.copyToClipboard(held.text)
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "doc.on.doc")
                        Text("Copy")
                    }
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(CDTheme.primaryButtonForeground(colorScheme))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 9)
                    .background(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .fill(CDTheme.primaryButtonFill(colorScheme))
                    )
                }
                .buttonStyle(.plain)

                Button {
                    viewModel.clearHeldDictation()
                } label: {
                    Text("Dismiss")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 9)
                        .background(
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .fill(CDTheme.subtleSurface(colorScheme))
                        )
                }
                .buttonStyle(.plain)
            }
        }
        .padding(16)
        .background(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .fill(CDTheme.cardBackground(colorScheme))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .strokeBorder(CDTheme.emeraldAccent(colorScheme).opacity(0.35), lineWidth: 1)
        )
    }

    private var emptyFeedPlaceholder: some View {
        VStack(spacing: 8) {
            Text("Your recent dictations will show up here.")
                .font(.subheadline.weight(.medium))
                .foregroundStyle(.secondary)
            Text("Switch to Clear Dictation with the Globe key in any app, then tap or hold the mic.")
                .font(.caption)
                .foregroundStyle(.tertiary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 24)
        .padding(.horizontal, 16)
    }
}

private struct StatChip: View {
    let icon: String
    let text: String
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: icon)
                .font(.system(size: 10, weight: .semibold))
            Text(text)
                .font(.caption.weight(.medium))
                .lineLimit(1)
        }
        .foregroundStyle(.secondary)
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(CDTheme.subtleSurface(colorScheme), in: Capsule())
    }
}

private struct DictationFeedRow: View {
    let item: DictationHistoryItem
    let onTap: () -> Void
    let onCopy: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Button(action: onTap) {
                VStack(alignment: .leading, spacing: 8) {
                    Text(item.cleanedText)
                        .font(.body)
                        .foregroundStyle(.primary)
                        .multilineTextAlignment(.leading)
                        .lineLimit(4)
                        .frame(maxWidth: .infinity, alignment: .leading)

                    HStack(spacing: 6) {
                        Text(item.createdAt.formatted(date: .omitted, time: .shortened))
                        Text("·")
                        Text("\(item.transcriptionMs + item.cleanupMs) ms")
                        if let cached = item.cachedInputTokens, cached > 0 {
                            Text("·")
                            Text("cached")
                                .foregroundStyle(.green)
                        }
                    }
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                }
            }
            .buttonStyle(.plain)

            Button(action: onCopy) {
                Image(systemName: "doc.on.doc")
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(.secondary)
                    .frame(width: 32, height: 32)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Copy dictation")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
    }
}

private struct ConditionalSearchableModifier: ViewModifier {
    let isEnabled: Bool
    @Binding var text: String
    let prompt: String

    @ViewBuilder
    func body(content: Content) -> some View {
        if isEnabled {
            content.searchable(text: $text, prompt: prompt)
        } else {
            content
        }
    }
}

private struct DictationDetailSheet: View {
    let item: DictationHistoryItem
    let onCopyCleaned: () -> Void
    let onCopyRaw: () -> Void
    let onDelete: () -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            Text("Cleaned Output")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                            Spacer()
                            Text(item.createdAt.formatted(date: .abbreviated, time: .shortened))
                                .font(.caption)
                                .foregroundStyle(.tertiary)
                        }

                        Text(item.cleanedText)
                            .font(.body)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)

                        Button {
                            onCopyCleaned()
                            dismiss()
                        } label: {
                            HStack(spacing: 6) {
                                Image(systemName: "doc.on.doc")
                                Text("Copy Cleaned Text")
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
                        .padding(.top, 4)
                    }
                    .padding(16)
                    .background(
                        RoundedRectangle(cornerRadius: 18, style: .continuous)
                            .fill(CDTheme.cardBackground(colorScheme))
                    )

                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            Text("Raw Whisper Transcript")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                            Spacer()
                            Button("Copy Raw") {
                                onCopyRaw()
                            }
                            .font(.caption.weight(.semibold))
                        }

                        Text(item.rawTranscript)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .padding(16)
                    .background(
                        RoundedRectangle(cornerRadius: 18, style: .continuous)
                            .fill(CDTheme.cardBackground(colorScheme))
                    )

                    VStack(alignment: .leading, spacing: 8) {
                        Text("Pipeline Metrics")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)

                        metricRow("Model", "\(item.provider.displayName) · \(item.model)")
                        metricRow("Whisper STT", "\(item.transcriptionMs) ms")
                        metricRow("LLM Cleanup", "\(item.cleanupMs) ms")
                        if let cached = item.cachedInputTokens, cached > 0 {
                            metricRow("Prompt Cache", "\(cached) input tokens hit")
                        }
                    }
                    .padding(16)
                    .background(
                        RoundedRectangle(cornerRadius: 18, style: .continuous)
                            .fill(CDTheme.cardBackground(colorScheme))
                    )
                }
                .padding(18)
            }
            .background(CDTheme.canvasBackground(colorScheme).ignoresSafeArea())
            .navigationTitle("Dictation")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button(role: .destructive) {
                        onDelete()
                    } label: {
                        Image(systemName: "trash")
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") {
                        dismiss()
                    }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }

    private func metricRow(_ label: String, _ value: String) -> some View {
        HStack {
            Text(label)
                .font(.subheadline)
                .foregroundStyle(.secondary)
            Spacer()
            Text(value)
                .font(.subheadline.monospacedDigit())
                .foregroundStyle(.primary)
        }
    }
}

import ClearDictationKit
import SwiftUI

struct HistoryView: View {
    @Bindable var viewModel: AppViewModel
    @State private var showClearHistoryConfirmation = false
    @State private var searchText = ""

    private var filteredHistory: [DictationHistoryItem] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return viewModel.history }
        return viewModel.history.filter {
            $0.cleanedText.localizedCaseInsensitiveContains(query) ||
            $0.rawTranscript.localizedCaseInsensitiveContains(query)
        }
    }

    var body: some View {
        NavigationStack {
            Group {
                if viewModel.heldDictation == nil && viewModel.history.isEmpty {
                    ContentUnavailableView(
                        "No Dictations Yet",
                        systemImage: "waveform.badge.mic",
                        description: Text("Dictations from the Clear Dictation keyboard will appear here with cleaned text, raw transcripts, and latency metrics.")
                    )
                } else {
                    List {
                        if let held = viewModel.heldDictation {
                            Section {
                                HeldDictationBannerCard(
                                    held: held,
                                    onCopy: { viewModel.copyToClipboard(held.text) },
                                    onClear: { viewModel.clearHeldDictation() }
                                )
                            } header: {
                                Text("Held Dictation")
                            } footer: {
                                Text("Saved when a dictation couldn't be inserted directly into the active field.")
                            }
                        }

                        if !viewModel.history.isEmpty {
                            Section {
                                if filteredHistory.isEmpty {
                                    Text("No dictations match \"\(searchText)\".")
                                        .font(.subheadline)
                                        .foregroundStyle(.secondary)
                                        .padding(.vertical, 4)
                                } else {
                                    ForEach(filteredHistory) { item in
                                        HistoryItemRow(
                                            item: item,
                                            onCopy: { viewModel.copyToClipboard($0) }
                                        )
                                        .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                                            Button(role: .destructive) {
                                                viewModel.deleteHistoryItem(item)
                                            } label: {
                                                Label("Delete", systemImage: "trash")
                                            }
                                        }
                                    }
                                }
                            } header: {
                                HStack {
                                    Text("Recent Dictations")
                                    Spacer()
                                    Text("\(filteredHistory.count)")
                                        .font(.caption.monospacedDigit())
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                    .searchable(text: $searchText, prompt: "Search dictations")
                    .refreshable {
                        viewModel.refreshHistory()
                    }
                }
            }
            .navigationTitle("History")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Clear History", role: .destructive) {
                        showClearHistoryConfirmation = true
                    }
                    .disabled(viewModel.history.isEmpty)
                }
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
                Text("This permanently deletes all saved dictation transcripts and metrics.")
            }
            .onAppear {
                viewModel.refreshHistory()
            }
        }
    }
}

private struct HeldDictationBannerCard: View {
    let held: HeldDictation
    let onCopy: () -> Void
    let onClear: () -> Void

    @State private var didCopy = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                HStack(spacing: 6) {
                    Image(systemName: "tray.full.fill")
                    Text("Ready to Paste")
                }
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(Color.accentColor)
                Spacer()
                Text(held.createdAt, style: .relative)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Text(held.text)
                .font(.body)
                .textSelection(.enabled)

            HStack(spacing: 10) {
                Button {
                    onCopy()
                    didCopy = true
                    Task {
                        try? await Task.sleep(for: .seconds(1.5))
                        didCopy = false
                    }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: didCopy ? "checkmark" : "doc.on.doc")
                        Text(didCopy ? "Copied" : "Copy")
                    }
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .tint(didCopy ? .green : .accentColor)
                .controlSize(.small)

                Button(role: .destructive) {
                    onClear()
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "xmark.circle")
                        Text("Clear")
                    }
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
        }
        .padding(.vertical, 6)
    }
}

private struct HistoryItemRow: View {
    let item: DictationHistoryItem
    let onCopy: (String) -> Void

    @State private var didCopy = false
    @State private var showRawTranscript = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 10) {
                Text(item.cleanedText)
                    .font(.body)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)

                Button {
                    onCopy(item.cleanedText)
                    didCopy = true
                    Task {
                        try? await Task.sleep(for: .seconds(1.5))
                        didCopy = false
                    }
                } label: {
                    Image(systemName: didCopy ? "checkmark.circle.fill" : "doc.on.doc")
                        .font(.body)
                        .foregroundStyle(didCopy ? .green : .accentColor)
                        .frame(width: 30, height: 30)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Copy cleaned text")
            }

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    MetricBadge(
                        text: "\(item.provider.displayName) · \(item.model)",
                        systemImage: "sparkles",
                        tint: .accentColor
                    )

                    MetricBadge(
                        text: "STT \(item.transcriptionMs) + Cleanup \(item.cleanupMs) ms",
                        systemImage: "gauge.with.dots.needle.67percent",
                        tint: .secondary
                    )

                    if let cached = item.cachedInputTokens, cached > 0 {
                        MetricBadge(
                            text: "\(cached) cached",
                            systemImage: "bolt.fill",
                            tint: .green
                        )
                    }
                }
            }

            HStack {
                Text(item.createdAt.formatted(date: .abbreviated, time: .shortened))
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                Spacer()
            }

            DisclosureGroup("Raw Whisper Transcript", isExpanded: $showRawTranscript) {
                Text(item.rawTranscript)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.top, 4)
            }
            .font(.caption.weight(.medium))
            .foregroundStyle(.secondary)
        }
        .padding(.vertical, 6)
    }
}

private struct MetricBadge: View {
    let text: String
    let systemImage: String
    let tint: Color

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: systemImage)
            Text(text)
        }
        .font(.caption2.weight(.medium))
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(tint.opacity(0.12), in: Capsule())
        .foregroundStyle(tint)
    }
}

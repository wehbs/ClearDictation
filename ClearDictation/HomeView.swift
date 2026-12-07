import ClearDictationKit
import SwiftUI

struct HomeView: View {
    @Bindable var viewModel: AppViewModel

    @Environment(\.colorScheme) private var colorScheme
    @State private var searchText = ""
    @State private var selectedItem: DictationHistoryItem?
    @State private var showClearHistoryConfirmation = false

    private var palette: TactilePalette {
        TactilePalette.resolve(viewModel.config.colorway, systemScheme: colorScheme)
    }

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
                LazyVStack(alignment: .leading, spacing: 16) {
                    oledHeroModule

                    if !viewModel.isSetupComplete {
                        setupActionCard
                    } else {
                        Button {
                            viewModel.selectedTab = .scratchpad
                        } label: {
                            TactileAccentButtonLabel(
                                title: "Try in Voice Scratchpad",
                                trailingIcon: "arrow.right",
                                palette: palette
                            )
                        }
                        .buttonStyle(TactilePressStyle())
                    }

                    if let held = viewModel.heldDictation {
                        heldDictationCard(held)
                    }

                    if !viewModel.history.isEmpty {
                        if groupedHistory.isEmpty {
                            Text("No recordings match \"\(searchText)\".")
                                .font(.subheadline)
                                .foregroundStyle(palette.inkSecondary)
                                .frame(maxWidth: .infinity, alignment: .center)
                                .padding(.vertical, 28)
                        } else {
                            ForEach(groupedHistory, id: \.title) { group in
                                VStack(alignment: .leading, spacing: 10) {
                                    TactileSectionLabel(
                                        title: group.title,
                                        detail: "\(group.items.count) \(group.items.count == 1 ? "CLIP" : "CLIPS")",
                                        palette: palette
                                    )

                                    VStack(spacing: 9) {
                                        ForEach(group.items) { item in
                                            DictationTapeCard(
                                                item: item,
                                                palette: palette,
                                                onTap: { selectedItem = item },
                                                onCopy: { viewModel.copyToClipboard(item.cleanedText) }
                                            )
                                        }
                                    }
                                }
                            }
                        }
                    } else if viewModel.isSetupComplete {
                        emptyFeedPlaceholder
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 10)
                .padding(.bottom, 28)
            }
            .background(palette.chassisGradient.ignoresSafeArea())
            .refreshable {
                viewModel.refreshLiveState()
            }
            .modifier(ConditionalSearchableModifier(isEnabled: !viewModel.history.isEmpty, text: $searchText, prompt: "Search recordings"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .principal) {
                    HStack(spacing: 8) {
                        TactileLED(color: palette.accent, size: 8)
                        VStack(alignment: .leading, spacing: 0) {
                            Text("Clear Dictation")
                                .font(.system(size: 16, weight: .bold))
                                .foregroundStyle(palette.inkPrimary)
                            Text("CD-01 · FIELD RECORDER")
                                .font(.system(size: 8.5, weight: .bold, design: .monospaced))
                                .tracking(0.8)
                                .foregroundStyle(palette.inkSecondary)
                        }
                    }
                }

                ToolbarItem(placement: .topBarLeading) {
                    Menu {
                        Button {
                            viewModel.isOnboardingPresented = true
                        } label: {
                            Label("Setup Checklist", systemImage: "checklist")
                        }

                        Menu {
                            ForEach(HardwareColorway.allCases) { cw in
                                Button {
                                    viewModel.selectColorway(cw)
                                } label: {
                                    if viewModel.config.colorway == cw {
                                        Label(cw.displayName, systemImage: "checkmark")
                                    } else {
                                        Text(cw.displayName)
                                    }
                                }
                            }
                        } label: {
                            Label("Hardware Colorway", systemImage: "paintpalette")
                        }

                        if !viewModel.history.isEmpty {
                            Divider()
                            Button(role: .destructive) {
                                showClearHistoryConfirmation = true
                            } label: {
                                Label("Clear History", systemImage: "trash")
                            }
                        }
                    } label: {
                        Image(systemName: "ellipsis.circle.fill")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(palette.inkPrimary)
                    }
                    .accessibilityLabel("More options")
                }

                ToolbarItem(placement: .topBarTrailing) {
                    CDSettingsGearButton(showIndicator: !viewModel.areKeysConfigured, palette: palette) {
                        viewModel.isSettingsPresented = true
                    }
                }
            }
            .sheet(item: $selectedItem) { item in
                DictationDetailSheet(
                    item: item,
                    palette: palette,
                    onCopyCleaned: { viewModel.copyToClipboard(item.cleanedText) },
                    onCopyRaw: { viewModel.copyToClipboard(item.rawTranscript, toast: "Raw transcript copied") },
                    onDelete: {
                        viewModel.deleteHistoryItem(item)
                        selectedItem = nil
                    }
                )
            }
            .confirmationDialog(
                "Clear Recording History?",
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

    // MARK: - Recessed OLED Hero Module

    private var oledHeroModule: some View {
        TactileOLEDContainer(palette: palette, cornerRadius: 20) {
            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    HStack(spacing: 6) {
                        TactileLED(
                            color: viewModel.isSetupComplete ? palette.ledGreen : palette.ledAmber,
                            size: 7
                        )
                        Text(viewModel.isSetupComplete ? "KEYBOARD READY" : "SETUP \(viewModel.completedSetupSteps)/3")
                            .font(.system(size: 10, weight: .bold, design: .monospaced))
                            .tracking(0.8)
                            .foregroundStyle(viewModel.isSetupComplete ? palette.ledGreen : palette.ledAmber)
                    }

                    Spacer()

                    Text("16KHZ · \(viewModel.config.transcriptionEngine.shortBadge)")
                        .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                        .tracking(0.7)
                        .foregroundStyle(Color.white.opacity(0.45))
                }

                HStack(alignment: .bottom) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(viewModel.totalWordsDictated.formatted())
                            .font(.system(size: 38, weight: .bold, design: .monospaced))
                            .foregroundStyle(.white)
                            .monospacedDigit()
                            .contentTransition(.numericText())

                        Text(
                            viewModel.history.isEmpty
                                ? "WORDS DICTATED · STANDBY"
                                : "WORDS ACROSS \(viewModel.history.count) \(viewModel.history.count == 1 ? "SESSION" : "SESSIONS")"
                        )
                        .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                        .tracking(0.8)
                        .foregroundStyle(Color.white.opacity(0.5))
                    }

                    Spacer()

                    // Signature miniature LED VU meter bars
                    MiniHardwareVUMeter(
                        litCount: viewModel.isSetupComplete ? (viewModel.history.isEmpty ? 3 : 5) : 1,
                        accent: palette.accent
                    )
                }

                Rectangle()
                    .fill(Color.white.opacity(0.09))
                    .frame(height: 1)

                HStack(spacing: 10) {
                    oledSpecCell(label: "MODEL", value: compactOLEDModel, highlight: false)
                    oledSpecCell(label: "STYLE", value: viewModel.activeStyleDisplay, highlight: false)
                    oledSpecCell(
                        label: "SPEED",
                        value: viewModel.averageLatencyMs.map { "\($0)ms" } ?? "READY",
                        highlight: true
                    )
                }
            }
            .padding(16)
        }
    }

    private var compactOLEDModel: String {
        let model = viewModel.activeModelDisplay
        if model == "gemini-3.5-transcribe" {
            return "gemini-3.5-stt"
        }
        return model
    }

    private func oledSpecCell(label: String, value: String, highlight: Bool) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(label)
                .font(.system(size: 8.5, weight: .bold, design: .monospaced))
                .tracking(0.8)
                .foregroundStyle(Color.white.opacity(0.42))
            Text(value)
                .font(.system(size: 11.5, weight: .bold, design: .monospaced))
                .foregroundStyle(highlight ? palette.accentHighlight : .white)
                .lineLimit(1)
                .minimumScaleFactor(0.72)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var setupActionCard: some View {
        Button {
            viewModel.isOnboardingPresented = true
        } label: {
            TactileAccentButtonLabel(
                title: "Finish Setup (\(viewModel.completedSetupSteps) of 3)",
                trailingIcon: "arrow.right",
                palette: palette
            )
        }
        .buttonStyle(TactilePressStyle())
    }

    private func heldDictationCard(_ held: HeldDictation) -> some View {
        TactileRaisedCard(palette: palette, cornerRadius: 18, isSelected: true) {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    HStack(spacing: 6) {
                        TactileLED(color: palette.accent, size: 7)
                        Text("HELD RECORDING")
                            .font(.system(size: 10, weight: .bold, design: .monospaced))
                            .tracking(0.8)
                            .foregroundStyle(palette.accent)
                    }

                    Spacer()

                    Text(held.createdAt, style: .relative)
                        .font(.system(size: 10, weight: .medium, design: .monospaced))
                        .foregroundStyle(palette.inkSecondary)
                }

                Text(held.text)
                    .font(.body)
                    .foregroundStyle(palette.inkPrimary)
                    .textSelection(.enabled)

                HStack(spacing: 10) {
                    Button {
                        viewModel.copyToClipboard(held.text)
                    } label: {
                        TactileKeycapButtonLabel(title: "Copy", icon: "doc.on.doc", palette: palette, isDark: true)
                    }
                    .buttonStyle(TactilePressStyle())

                    Button {
                        viewModel.clearHeldDictation()
                    } label: {
                        TactileKeycapButtonLabel(title: "Dismiss", icon: nil, palette: palette, isDark: false)
                    }
                    .buttonStyle(TactilePressStyle())
                }
            }
            .padding(14)
        }
    }

    private var emptyFeedPlaceholder: some View {
        TactileRaisedCard(palette: palette, cornerRadius: 18) {
            VStack(spacing: 8) {
                HStack(spacing: 5) {
                    ForEach(0..<10, id: \.self) { _ in
                        Circle()
                            .fill(palette.grilleDot)
                            .frame(width: 4, height: 4)
                    }
                }
                .padding(.bottom, 4)

                Text("No recordings yet")
                    .font(.subheadline.weight(.bold))
                    .foregroundStyle(palette.inkPrimary)

                Text("Switch to Clear Dictation with the Globe key in any app, then tap or hold the shutter mic.")
                    .font(.caption)
                    .foregroundStyle(palette.inkSecondary)
                    .multilineTextAlignment(.center)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 22)
            .padding(.horizontal, 16)
        }
    }
}

private struct MiniHardwareVUMeter: View {
    let litCount: Int
    let accent: Color
    private let heights: [CGFloat] = [9, 14, 20, 26, 18, 23, 15]

    var body: some View {
        HStack(alignment: .bottom, spacing: 3) {
            ForEach(Array(heights.enumerated()), id: \.offset) { index, height in
                let isLit = index < litCount
                RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                    .fill(isLit ? accent : Color.white.opacity(0.14))
                    .frame(width: 4.5, height: height)
                    .shadow(color: isLit ? accent.opacity(0.6) : .clear, radius: 4)
            }
        }
        .frame(height: 28, alignment: .bottom)
    }
}

private struct DictationTapeCard: View {
    let item: DictationHistoryItem
    let palette: TactilePalette
    let onTap: () -> Void
    let onCopy: () -> Void

    private var wordCount: Int {
        item.cleanedText.split(whereSeparator: \.isWhitespace).count
    }

    var body: some View {
        TactileRaisedCard(palette: palette, cornerRadius: 16) {
            HStack(alignment: .top, spacing: 10) {
                Button(action: onTap) {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(item.cleanedText)
                            .font(.subheadline)
                            .foregroundStyle(palette.inkPrimary)
                            .multilineTextAlignment(.leading)
                            .lineLimit(4)
                            .frame(maxWidth: .infinity, alignment: .leading)

                        HStack(spacing: 6) {
                            Text(item.createdAt.formatted(date: .omitted, time: .shortened))
                            Text("·")
                            Text("\(wordCount) \(wordCount == 1 ? "word" : "words")")
                            Spacer()
                            Text("\(item.transcriptionMs + item.cleanupMs)ms")
                                .foregroundStyle(palette.accent)
                            if let cached = item.cachedInputTokens, cached > 0 {
                                Text("· CACHED")
                                    .foregroundStyle(palette.accent)
                            }
                        }
                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                        .foregroundStyle(palette.inkSecondary)
                    }
                }
                .buttonStyle(.plain)

                Button(action: onCopy) {
                    Image(systemName: "doc.on.doc")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(palette.inkSecondary)
                        .frame(width: 30, height: 30)
                        .background(palette.subtleRecess, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                }
                .buttonStyle(TactilePressStyle(travel: 1))
                .accessibilityLabel("Copy dictation")
            }
            .padding(13)
        }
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
    let palette: TactilePalette
    let onCopyCleaned: () -> Void
    let onCopyRaw: () -> Void
    let onDelete: () -> Void

    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    TactileOLEDContainer(palette: palette, cornerRadius: 18) {
                        VStack(alignment: .leading, spacing: 10) {
                            HStack {
                                HStack(spacing: 6) {
                                    TactileLED(color: palette.ledGreen, size: 6)
                                    Text("CLEANED OUTPUT")
                                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                                        .tracking(0.8)
                                        .foregroundStyle(palette.ledGreen)
                                }
                                Spacer()
                                Text(item.createdAt.formatted(date: .abbreviated, time: .shortened))
                                    .font(.system(size: 10, design: .monospaced))
                                    .foregroundStyle(Color.white.opacity(0.45))
                            }

                            Text(item.cleanedText)
                                .font(.body)
                                .foregroundStyle(.white)
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .padding(16)
                    }

                    Button {
                        onCopyCleaned()
                        dismiss()
                    } label: {
                        TactileAccentButtonLabel(
                            title: "Copy Cleaned Text",
                            trailingIcon: "doc.on.doc",
                            palette: palette
                        )
                    }
                    .buttonStyle(TactilePressStyle())

                    TactileRaisedCard(palette: palette, cornerRadius: 16) {
                        VStack(alignment: .leading, spacing: 8) {
                            HStack {
                                Text("RAW WHISPER TRANSCRIPT")
                                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                                    .tracking(0.8)
                                    .foregroundStyle(palette.inkSecondary)
                                Spacer()
                                Button("Copy Raw") {
                                    onCopyRaw()
                                }
                                .font(.caption.weight(.bold))
                                .foregroundStyle(palette.accent)
                            }

                            Text(item.rawTranscript)
                                .font(.subheadline)
                                .foregroundStyle(palette.inkSecondary)
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .padding(14)
                    }

                    TactileRaisedCard(palette: palette, cornerRadius: 16) {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("TELEMETRY")
                                .font(.system(size: 10, weight: .bold, design: .monospaced))
                                .tracking(0.8)
                                .foregroundStyle(palette.inkSecondary)

                            metricRow("Model", "\(item.provider.displayName) · \(item.model)")
                            metricRow("Whisper STT", "\(item.transcriptionMs) ms")
                            metricRow("LLM Cleanup", "\(item.cleanupMs) ms")
                            if let cached = item.cachedInputTokens, cached > 0 {
                                metricRow("Prompt Cache", "\(cached) tokens hit")
                            }
                        }
                        .padding(14)
                    }
                }
                .padding(16)
            }
            .background(palette.chassisGradient.ignoresSafeArea())
            .navigationTitle("Recording")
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
                    .fontWeight(.semibold)
                }
            }
        }
        .presentationDetents([.medium, .large])
    }

    private func metricRow(_ label: String, _ value: String) -> some View {
        HStack {
            Text(label)
                .font(.caption.weight(.medium))
                .foregroundStyle(palette.inkSecondary)
            Spacer()
            Text(value)
                .font(.system(size: 12, weight: .semibold, design: .monospaced))
                .foregroundStyle(palette.inkPrimary)
        }
    }
}

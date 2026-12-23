import ClearDictationKit
import SwiftUI

struct ScratchpadView: View {
    @Bindable var viewModel: AppViewModel
    @FocusState private var isFocused: Bool
    @State private var localModels = CohereNanoDownloadManager.shared
    @State private var localCleanup = LocalCleanupDownloadManager.shared

    private var needsCohereOptimization: Bool {
        viewModel.config.transcriptionEngine == .cohereNano
            && localModels.needsKeyboardOptimization
    }

    private var needsLocalCleanupOptimization: Bool {
        viewModel.config.needsLocalCleanupModel
            && localCleanup.needsKeyboardOptimization
    }

    private var needsKeyboardOptimization: Bool {
        needsCohereOptimization || needsLocalCleanupOptimization
    }

    private var optimizationSecondsEstimate: Int {
        ModelSetupCoordinator.keyboardOptimizationSeconds(
            needsCohere: needsCohereOptimization,
            needsLocalCleanup: needsLocalCleanupOptimization
        )
    }

    private var showsFirstDictationDemoPrompt: Bool {
        viewModel.history.isEmpty
            && viewModel.isSetupComplete
            && viewModel.config.isEffectiveCleanupActive
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if needsKeyboardOptimization {
                warmupGuidanceBanner
            }

            TextEditor(text: $viewModel.playgroundText)
                .font(.title3)
                .lineSpacing(5)
                .foregroundStyle(AppTheme.textBase)
                .scrollContentBackground(.hidden)
                .focused($isFocused)
                .accessibilityLabel("Scratchpad")
                .overlay(alignment: .topLeading) {
                    if viewModel.playgroundText.isEmpty {
                        placeholderView
                            .font(.title3)
                            .foregroundStyle(AppTheme.textFaint)
                            .padding(.leading, 5)
                            .padding(.top, 8)
                            .allowsHitTesting(false)
                    }
                }

            ScratchpadFooter(viewModel: viewModel)
        }
        .padding(.horizontal, AppTheme.pageMargin)
        .padding(.bottom, 8)
        .frame(maxWidth: 620)
        .frame(maxWidth: .infinity)
        .navigationTitle("Scratchpad")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            localModels.refreshKeyboardWarmupStatus()
            localCleanup.refreshKeyboardWarmupStatus()
            isFocused = true
        }
        .task(id: needsKeyboardOptimization) {
            guard needsKeyboardOptimization else { return }
            while !Task.isCancelled && needsKeyboardOptimization {
                localModels.refreshKeyboardWarmupStatus()
                localCleanup.refreshKeyboardWarmupStatus()
                try? await Task.sleep(for: .milliseconds(750))
            }
        }
    }

    private var warmupGuidanceBanner: some View {
        HStack(spacing: 10) {
            if localModels.isKeyboardWarmupInProgress {
                ProgressView()
                    .controlSize(.small)
                    .tint(AppTheme.accent)
            } else {
                Image(systemName: "globe")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(AppTheme.textMuted)
                    .accessibilityHidden(true)
            }

            Group {
                if localModels.isKeyboardWarmupInProgress {
                    Text("Optimizing on-device models… Ready in a moment.")
                } else {
                    Text("One-time setup (~\(optimizationSecondsEstimate)s): Hold \(Image(systemName: "globe")) and choose Clear Dictation.")
                }
            }
            .font(.footnote)
            .foregroundStyle(AppTheme.textMuted)
            .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(AppTheme.bgBase, in: RoundedRectangle(cornerRadius: AppTheme.controlRadius, style: .continuous))
    }

    @ViewBuilder
    private var placeholderView: some View {
        if !viewModel.isKeyboardEnabled {
            Text("Hold \(Image(systemName: "globe")) and choose Clear Dictation.")
        } else if showsFirstDictationDemoPrompt {
            Text("Try saying: “Let’s move the meeting to Thursday—actually make that Friday at 2 PM.”")
        } else {
            Text("Start writing…")
        }
    }
}

struct ScratchpadFooter: View {
    let viewModel: AppViewModel
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        HStack(spacing: 16) {
            if !typeSize.isAccessibilitySize && !viewModel.playgroundText.isEmpty {
                let count = viewModel.playgroundText.split(whereSeparator: \.isWhitespace).count
                Text(count == 1 ? "1 word" : "\(count) words")
                    .font(.footnote)
                    .foregroundStyle(AppTheme.textMuted)
                Spacer(minLength: 0)
            }
            if !viewModel.playgroundText.isEmpty {
                Button("Clear", role: .destructive, action: viewModel.clearScratchpad)
                ScratchpadCopyButton(viewModel: viewModel)
            }
            Button("Done") { viewModel.isEditingScratchpad = false }
                .frame(minWidth: 44, minHeight: 44)
        }
        .buttonStyle(.borderless)
        .font(.subheadline.weight(.semibold))
        .frame(maxWidth: .infinity, alignment: .trailing)
    }
}

private struct ScratchpadCopyButton: View {
    let viewModel: AppViewModel
    @State private var copyID: UUID?

    var body: some View {
        Button {
            viewModel.copyToClipboard(viewModel.playgroundText)
            copyID = UUID()
        } label: {
            Label("Copy", systemImage: copyID == nil ? "doc.on.doc" : "checkmark")
                .labelStyle(.iconOnly)
                .foregroundStyle(copyID == nil ? AppTheme.accent : AppTheme.success)
                .frame(minWidth: 44, minHeight: 44)
        }
        .onChange(of: viewModel.playgroundText) { copyID = nil }
        .task(id: copyID) {
            guard copyID != nil else { return }
            try? await Task.sleep(for: .seconds(1.5))
            if !Task.isCancelled { copyID = nil }
        }
    }
}

import SwiftUI

struct ScratchpadView: View {
    @Bindable var viewModel: AppViewModel
    @FocusState private var isFocused: Bool
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            TextEditor(text: $viewModel.playgroundText)
                .font(.title3)
                .lineSpacing(5)
                .foregroundStyle(AppTheme.textBase)
                .scrollContentBackground(.hidden)
                .focused($isFocused)
                .accessibilityLabel("Scratchpad")
                .overlay(alignment: .topLeading) {
                    if viewModel.playgroundText.isEmpty {
                        Text(viewModel.isKeyboardEnabled ? "Start writing…" : "Hold \(Image(systemName: "globe")) and choose Clear Dictation.")
                            .font(.title3)
                            .foregroundStyle(AppTheme.textFaint)
                            .padding(.leading, 5)
                            .padding(.top, 8)
                            .allowsHitTesting(false)
                    }
                }

            HStack(spacing: 16) {
                if !typeSize.isAccessibilitySize && !viewModel.playgroundText.isEmpty {
                    let count = viewModel.playgroundText.split(whereSeparator: \.isWhitespace).count
                    Text(count == 1 ? "1 word" : "\(count) words")
                        .font(.footnote)
                        .foregroundStyle(AppTheme.textMuted)
                }
                Spacer()
                if !viewModel.playgroundText.isEmpty {
                    Button("Clear") {
                        let previous = viewModel.playgroundText
                        viewModel.playgroundText = ""
                        viewModel.showToast("Cleared", actionTitle: "Undo") {
                            viewModel.playgroundText = previous + viewModel.playgroundText
                        }
                    }
                    .foregroundStyle(AppTheme.textMuted)
                    Button {
                        viewModel.copyToClipboard(viewModel.playgroundText, toast: "Copied")
                    } label: {
                        Label("Copy", systemImage: "doc.on.doc")
                            .labelStyle(.iconOnly)
                            .frame(minWidth: 44, minHeight: 44)
                    }
                }
                Button("Done") { viewModel.isEditingScratchpad = false }
                    .frame(minWidth: 44, minHeight: 44)
            }
            .buttonStyle(.borderless)
            .font(.subheadline.weight(.semibold))
        }
        .padding(.horizontal, AppTheme.pageMargin)
        .padding(.bottom, 8)
        .frame(maxWidth: 620)
        .frame(maxWidth: .infinity)
        .safeAreaInset(edge: .top, spacing: 0) {
            PageHeading(title: "Scratchpad")
                .padding(.top, 16)
        }
        .onAppear { isFocused = true }
    }
}

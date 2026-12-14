import SwiftUI

struct ScratchpadView: View {
    @Bindable var viewModel: AppViewModel
    @FocusState private var isFocused: Bool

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

            ScratchpadFooter(viewModel: viewModel)
        }
        .padding(.horizontal, AppTheme.pageMargin)
        .padding(.bottom, 8)
        .frame(maxWidth: 620)
        .frame(maxWidth: .infinity)
        .navigationTitle("Scratchpad")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { isFocused = true }
    }
}

struct ScratchpadFooter: View {
    let viewModel: AppViewModel
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        VStack(spacing: 8) {
            if let banner = PlainToastBanner(viewModel) {
                banner
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity)
                    .transition(.opacity)
            }

            HStack(spacing: 16) {
                if !typeSize.isAccessibilitySize && !viewModel.playgroundText.isEmpty {
                    let count = viewModel.playgroundText.split(whereSeparator: \.isWhitespace).count
                    Text(count == 1 ? "1 word" : "\(count) words")
                        .font(.footnote)
                        .foregroundStyle(AppTheme.textMuted)
                    Spacer(minLength: 0)
                }
                if !viewModel.playgroundText.isEmpty {
                    Button("Clear", role: .destructive) {
                        let previous = viewModel.playgroundText
                        viewModel.playgroundText = ""
                        viewModel.showToast("Cleared", actionTitle: "Undo") {
                            viewModel.playgroundText = previous + viewModel.playgroundText
                        }
                    }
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
            .frame(maxWidth: .infinity, alignment: .trailing)
        }
    }
}

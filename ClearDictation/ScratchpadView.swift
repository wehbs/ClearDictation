import SwiftUI

struct ScratchpadView: View {
    @Bindable var viewModel: AppViewModel
    @FocusState private var isFocused: Bool

    private var wordCount: Int {
        viewModel.playgroundText.split(whereSeparator: \.isWhitespace).count
    }

    var body: some View {
        PlainPageScaffold(title: "Voice Scratchpad") {
            PlainCard {
                ZStack(alignment: .topLeading) {
                    if viewModel.playgroundText.isEmpty {
                        Text("Tap here, switch to Clear Dictation with the Globe key, and test dictating…")
                            .font(.body)
                            .foregroundStyle(AppTheme.textFaint)
                            .padding(.top, 8)
                            .padding(.leading, 4)
                            .allowsHitTesting(false)
                    }

                    TextEditor(text: $viewModel.playgroundText)
                        .font(.body)
                        .foregroundStyle(AppTheme.textBase)
                        .scrollContentBackground(.hidden)
                        .frame(minHeight: 240)
                        .focused($isFocused)
                        .accessibilityLabel("Voice scratchpad")
                }
                .padding(14)
            }

            HStack {
                Text(wordCount == 1 ? "1 word" : "\(wordCount) words")
                    .font(.footnote)
                    .foregroundStyle(AppTheme.textFaint)

                Spacer()

                if !viewModel.playgroundText.isEmpty {
                    Button("Clear") {
                        viewModel.playgroundText = ""
                    }
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(AppTheme.textMuted)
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
            .padding(.horizontal, 4)
        }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                if isFocused {
                    Button("Done") { isFocused = false }
                }
            }
        }
    }
}

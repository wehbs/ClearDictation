import SwiftUI

struct ScratchpadView: View {
    @Bindable var viewModel: AppViewModel
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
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

            if viewModel.playgroundText.isEmpty {
                PlainSectionFooter(text: "Hold Dictate to speak, or tap once for hands-free recording.")
            }

            let metaAndActions = Group {
                Text(wordCount == 1 ? "1 word" : "\(wordCount) words")
                    .font(.footnote)
                    .foregroundStyle(AppTheme.textFaint)

                if !dynamicTypeSize.isAccessibilitySize {
                    Spacer()
                }

                if !viewModel.playgroundText.isEmpty {
                    HStack(spacing: 12) {
                        Button {
                            viewModel.playgroundText = ""
                        } label: {
                            Text("Clear")
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(AppTheme.textMuted)
                                .padding(.horizontal, 8)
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

            Group {
                if dynamicTypeSize.isAccessibilitySize {
                    VStack(alignment: .leading, spacing: 8) { metaAndActions }
                } else {
                    HStack { metaAndActions }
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

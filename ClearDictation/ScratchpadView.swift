import SwiftUI

struct ScratchpadView: View {
    @Bindable var viewModel: AppViewModel

    @Environment(\.colorScheme) private var colorScheme
    @FocusState private var isFocused: Bool

    private var wordCount: Int {
        viewModel.playgroundText.split(whereSeparator: \.isWhitespace).count
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    HStack {
                        Text("Voice Scratchpad")
                            .font(CDTheme.serif(26, weight: .regular))
                            .foregroundStyle(.primary)

                        Spacer()

                        if wordCount > 0 {
                            Text("\(wordCount) \(wordCount == 1 ? "word" : "words")")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 4)
                                .background(CDTheme.subtleSurface(colorScheme), in: Capsule())
                        }
                    }
                    .padding(.horizontal, 2)

                    ZStack(alignment: .topLeading) {
                        TextEditor(text: $viewModel.playgroundText)
                            .focused($isFocused)
                            .font(.body)
                            .frame(minHeight: 260)
                            .scrollContentBackground(.hidden)
                            .padding(14)

                        if viewModel.playgroundText.isEmpty {
                            Text("Tap here, switch to Clear Dictation with the Globe key, and tap or hold the mic to dictate…")
                                .font(.body)
                                .foregroundStyle(.tertiary)
                                .padding(.horizontal, 19)
                                .padding(.vertical, 22)
                                .allowsHitTesting(false)
                        }
                    }
                    .background(
                        RoundedRectangle(cornerRadius: 22, style: .continuous)
                            .fill(CDTheme.cardBackground(colorScheme))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 22, style: .continuous)
                            .strokeBorder(
                                isFocused
                                    ? CDTheme.emeraldAccent(colorScheme).opacity(0.6)
                                    : CDTheme.cardBorder(colorScheme),
                                lineWidth: isFocused ? 1.5 : 1
                            )
                    )

                    HStack(spacing: 10) {
                        Button {
                            viewModel.copyToClipboard(viewModel.playgroundText)
                        } label: {
                            HStack(spacing: 6) {
                                Image(systemName: "doc.on.doc")
                                Text("Copy")
                            }
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(
                                viewModel.playgroundText.isEmpty
                                    ? Color.secondary
                                    : CDTheme.primaryButtonForeground(colorScheme)
                            )
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 12)
                            .background(
                                RoundedRectangle(cornerRadius: 14, style: .continuous)
                                    .fill(
                                        viewModel.playgroundText.isEmpty
                                            ? CDTheme.subtleSurface(colorScheme)
                                            : CDTheme.primaryButtonFill(colorScheme)
                                    )
                            )
                        }
                        .buttonStyle(.plain)
                        .disabled(viewModel.playgroundText.isEmpty)

                        Button {
                            viewModel.playgroundText = ""
                        } label: {
                            HStack(spacing: 6) {
                                Image(systemName: "trash")
                                Text("Clear")
                            }
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(.primary)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 12)
                            .background(
                                RoundedRectangle(cornerRadius: 14, style: .continuous)
                                    .fill(CDTheme.cardBackground(colorScheme))
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 14, style: .continuous)
                                    .strokeBorder(CDTheme.cardBorder(colorScheme), lineWidth: 1)
                            )
                        }
                        .buttonStyle(.plain)
                        .disabled(viewModel.playgroundText.isEmpty)
                        .opacity(viewModel.playgroundText.isEmpty ? 0.35 : 1.0)
                    }

                    Text("Great for drafting quick notes or testing your keyboard, custom dictionary, and writing style.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 4)
                }
                .padding(.horizontal, 18)
                .padding(.top, 10)
                .padding(.bottom, 28)
            }
            .scrollDismissesKeyboard(.interactively)
            .background(CDTheme.canvasBackground(colorScheme).ignoresSafeArea())
            .navigationTitle("Scratchpad")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    if isFocused {
                        Button("Done") {
                            isFocused = false
                        }
                        .fontWeight(.semibold)
                    } else {
                        CDSettingsGearButton(showIndicator: !viewModel.areKeysConfigured) {
                            viewModel.isSettingsPresented = true
                        }
                    }
                }
            }
        }
    }
}

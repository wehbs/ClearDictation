import ClearDictationKit
import SwiftUI

struct ScratchpadView: View {
    @Bindable var viewModel: AppViewModel

    @Environment(\.colorScheme) private var colorScheme
    @FocusState private var isFocused: Bool

    private var palette: TactilePalette {
        TactilePalette.resolve(viewModel.config.colorway, systemScheme: colorScheme)
    }

    private var wordCount: Int {
        viewModel.playgroundText.split(whereSeparator: \.isWhitespace).count
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    TactileSectionLabel(
                        title: "LIVE KEYBOARD TEST",
                        detail: wordCount > 0 ? "\(wordCount) \(wordCount == 1 ? "WORD" : "WORDS")" : viewModel.config.style.displayName.uppercased(),
                        palette: palette
                    )

                    // Recessed dark OLED scratchpad display
                    TactileOLEDContainer(palette: palette, cornerRadius: 20) {
                        VStack(alignment: .leading, spacing: 0) {
                            HStack {
                                HStack(spacing: 6) {
                                    TactileLED(
                                        color: isFocused ? palette.accent : palette.ledGreen,
                                        size: 6
                                    )
                                    Text("BUFFER · \(viewModel.config.language.uppercased()) · \(viewModel.config.style.displayName.uppercased())")
                                        .font(.system(size: 9, weight: .bold, design: .monospaced))
                                        .tracking(0.8)
                                        .foregroundStyle(Color.white.opacity(0.48))
                                        .lineLimit(1)
                                }
                                Spacer()
                            }
                            .padding(.horizontal, 14)
                            .padding(.top, 12)
                            .padding(.bottom, 4)

                            ZStack(alignment: .topLeading) {
                                TextEditor(text: $viewModel.playgroundText)
                                    .focused($isFocused)
                                    .font(.body)
                                    .foregroundStyle(.white)
                                    .tint(palette.accentHighlight)
                                    .frame(minHeight: 248)
                                    .scrollContentBackground(.hidden)
                                    .padding(.horizontal, 10)
                                    .padding(.bottom, 10)

                                if viewModel.playgroundText.isEmpty {
                                    Text("Tap here, switch to Clear Dictation with the Globe key, and tap or hold the shutter mic to dictate…")
                                        .font(.body)
                                        .foregroundStyle(Color.white.opacity(0.36))
                                        .padding(.horizontal, 15)
                                        .padding(.vertical, 8)
                                        .allowsHitTesting(false)
                                }
                            }
                        }
                    }
                    .overlay(
                        RoundedRectangle(cornerRadius: 20, style: .continuous)
                            .strokeBorder(
                                isFocused ? palette.accent.opacity(0.75) : Color.clear,
                                lineWidth: 1.5
                            )
                    )

                    HStack(spacing: 10) {
                        Button {
                            viewModel.copyToClipboard(viewModel.playgroundText)
                        } label: {
                            TactileKeycapButtonLabel(
                                title: "Copy",
                                icon: "doc.on.doc",
                                palette: palette,
                                isDark: true
                            )
                        }
                        .buttonStyle(TactilePressStyle())
                        .disabled(viewModel.playgroundText.isEmpty)
                        .opacity(viewModel.playgroundText.isEmpty ? 0.4 : 1.0)

                        Button {
                            viewModel.playgroundText = ""
                        } label: {
                            TactileKeycapButtonLabel(
                                title: "Clear",
                                icon: "trash",
                                palette: palette,
                                isDark: false
                            )
                        }
                        .buttonStyle(TactilePressStyle())
                        .disabled(viewModel.playgroundText.isEmpty)
                        .opacity(viewModel.playgroundText.isEmpty ? 0.4 : 1.0)
                    }

                    Text("Great for drafting quick notes or testing your shutter mic, custom lexicon, and writing style.")
                        .font(.caption)
                        .foregroundStyle(palette.inkSecondary)
                        .padding(.horizontal, 4)
                }
                .padding(.horizontal, 16)
                .padding(.top, 10)
                .padding(.bottom, 28)
            }
            .scrollDismissesKeyboard(.interactively)
            .background(palette.chassisGradient.ignoresSafeArea())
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
                        CDSettingsGearButton(showIndicator: !viewModel.areKeysConfigured, palette: palette) {
                            viewModel.isSettingsPresented = true
                        }
                    }
                }
            }
        }
    }
}

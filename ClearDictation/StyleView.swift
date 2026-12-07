import ClearDictationKit
import SwiftUI

struct StyleView: View {
    @Bindable var viewModel: AppViewModel
    @Environment(\.colorScheme) private var colorScheme
    @State private var showCorePromptInspector = false

    private var palette: TactilePalette {
        TactilePalette.resolve(viewModel.config.colorway, systemScheme: colorScheme)
    }

    private let columns = [
        GridItem(.flexible(), spacing: 10),
        GridItem(.flexible(), spacing: 10),
    ]

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    // Recessed OLED active-profile monitor
                    TactileOLEDContainer(palette: palette, cornerRadius: 18) {
                        VStack(alignment: .leading, spacing: 8) {
                            HStack {
                                HStack(spacing: 6) {
                                    TactileLED(color: palette.accent, size: 7)
                                    Text("ACTIVE STYLE PROFILE")
                                        .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                                        .tracking(0.8)
                                        .foregroundStyle(palette.accentHighlight)
                                }
                                Spacer()
                                if let idx = DictationStyle.allCases.firstIndex(of: viewModel.config.style) {
                                    Text("0\(idx + 1) / 0\(DictationStyle.allCases.count)")
                                        .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                                        .foregroundStyle(Color.white.opacity(0.45))
                                }
                            }

                            Text(viewModel.config.style.displayName)
                                .font(.headline.weight(.bold))
                                .foregroundStyle(.white)

                            Text(viewModel.config.style.exampleText)
                                .font(.footnote)
                                .foregroundStyle(Color.white.opacity(0.76))
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .padding(15)
                    }

                    VStack(alignment: .leading, spacing: 10) {
                        TactileSectionLabel(title: "HARDWARE PRESETS", detail: "TAP TO ENGAGE", palette: palette)

                        LazyVGrid(columns: columns, spacing: 10) {
                            ForEach(DictationStyle.allCases) { style in
                                StyleSwitchCard(
                                    style: style,
                                    isSelected: viewModel.config.style == style,
                                    palette: palette,
                                    onSelect: { viewModel.selectStyle(style) }
                                )
                            }
                        }
                    }

                    VStack(alignment: .leading, spacing: 10) {
                        TactileSectionLabel(title: "CUSTOMIZATION", palette: palette)

                        NavigationLink {
                            CustomInstructionsEditorView(viewModel: viewModel)
                        } label: {
                            TactileRaisedCard(palette: palette, cornerRadius: 16, isSelected: viewModel.hasCustomInstructions) {
                                HStack(spacing: 12) {
                                    ZStack {
                                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                                            .fill(palette.oledBackground)
                                            .frame(width: 36, height: 36)
                                        Image(systemName: "slider.horizontal.3")
                                            .font(.system(size: 14, weight: .bold))
                                            .foregroundStyle(palette.accentHighlight)
                                    }

                                    VStack(alignment: .leading, spacing: 3) {
                                        HStack(spacing: 6) {
                                            Text("Custom Instructions")
                                                .font(.subheadline.weight(.bold))
                                                .foregroundStyle(palette.inkPrimary)

                                            if viewModel.hasCustomInstructions {
                                                CDStatusPill(text: "Active", color: palette.accent)
                                            }
                                        }

                                        Text(
                                            viewModel.hasCustomInstructions
                                                ? viewModel.config.customInstructions.trimmingCharacters(in: .whitespacesAndNewlines)
                                                : "Add rules like \"No em-dashes\" or \"Use UK spelling\""
                                        )
                                        .font(.caption)
                                        .foregroundStyle(palette.inkSecondary)
                                        .lineLimit(2)
                                    }

                                    Spacer()

                                    Image(systemName: "chevron.right")
                                        .font(.caption.weight(.bold))
                                        .foregroundStyle(palette.inkTertiary)
                                }
                                .padding(14)
                            }
                        }
                        .buttonStyle(TactilePressStyle(travel: 1.5))

                        Button {
                            showCorePromptInspector = true
                        } label: {
                            HStack(spacing: 10) {
                                Image(systemName: "lock.shield.fill")
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(palette.inkSecondary)

                                VStack(alignment: .leading, spacing: 2) {
                                    Text("Inspect Core Engine Prompt")
                                        .font(.footnote.weight(.semibold))
                                        .foregroundStyle(palette.inkPrimary)
                                    Text("Read-only · App-managed rules & <output> contract")
                                        .font(.caption2)
                                        .foregroundStyle(palette.inkSecondary)
                                }

                                Spacer()

                                Image(systemName: "chevron.right")
                                    .font(.caption2.weight(.bold))
                                    .foregroundStyle(palette.inkTertiary)
                            }
                            .padding(.horizontal, 14)
                            .padding(.vertical, 12)
                            .background(
                                RoundedRectangle(cornerRadius: 14, style: .continuous)
                                    .fill(palette.subtleRecess)
                            )
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 10)
                .padding(.bottom, 28)
            }
            .background(palette.chassisGradient.ignoresSafeArea())
            .navigationTitle("Style")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    CDSettingsGearButton(showIndicator: !viewModel.areKeysConfigured, palette: palette) {
                        viewModel.isSettingsPresented = true
                    }
                }
            }
            .sheet(isPresented: $showCorePromptInspector) {
                CorePromptInspectorSheet(
                    palette: palette,
                    onCopy: {
                        viewModel.copyToClipboard(
                            ClearDictationConstants.defaultSystemPrompt,
                            toast: "Core prompt copied"
                        )
                    }
                )
            }
        }
    }
}

private struct StyleSwitchCard: View {
    let style: DictationStyle
    let isSelected: Bool
    let palette: TactilePalette
    let onSelect: () -> Void

    var body: some View {
        Button(action: onSelect) {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    TactileLED(
                        color: isSelected ? palette.accent : palette.inkTertiary.opacity(0.4),
                        size: 8,
                        glowing: isSelected
                    )
                    Spacer()
                    if isSelected {
                        Text("ON")
                            .font(.system(size: 9, weight: .bold, design: .monospaced))
                            .foregroundStyle(palette.accent)
                    }
                }

                Text(style.displayName)
                    .font(.subheadline.weight(.bold))
                    .foregroundStyle(palette.keyInk)
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)

                Text(style.subtitle)
                    .font(.caption2)
                    .foregroundStyle(palette.inkSecondary)
                    .multilineTextAlignment(.leading)
                    .lineLimit(3)
                    .fixedSize(horizontal: false, vertical: true)

                Spacer(minLength: 0)
            }
            .frame(maxWidth: .infinity, minHeight: 112, alignment: .topLeading)
            .padding(13)
            .background(
                ZStack {
                    if !isSelected {
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .fill(palette.keyLip)
                            .offset(y: 3)
                    }

                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .fill(isSelected ? palette.cardGradient : palette.keyGradient)
                        .overlay(
                            RoundedRectangle(cornerRadius: 16, style: .continuous)
                                .strokeBorder(
                                    isSelected ? palette.accent : palette.cardBorder,
                                    lineWidth: isSelected ? 1.8 : 1
                                )
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 16, style: .continuous)
                                .strokeBorder(
                                    LinearGradient(
                                        colors: [palette.topBevelHighlight, .clear],
                                        startPoint: .top,
                                        endPoint: .bottom
                                    ),
                                    lineWidth: 1
                                )
                                .allowsHitTesting(false)
                        )
                }
            )
            .shadow(
                color: isSelected
                    ? palette.accent.opacity(0.18)
                    : Color.black.opacity(palette.isLightChassis ? 0.10 : 0.28),
                radius: isSelected ? 6 : 4,
                y: isSelected ? 2 : 3
            )
            .offset(y: isSelected ? 2 : 0)
            .padding(.bottom, 3)
        }
        .buttonStyle(TactilePressStyle(travel: 1.5))
    }
}

struct CustomInstructionsEditorView: View {
    @Bindable var viewModel: AppViewModel
    @FocusState private var isEditorFocused: Bool
    @Environment(\.colorScheme) private var colorScheme

    private var palette: TactilePalette {
        TactilePalette.resolve(viewModel.config.colorway, systemScheme: colorScheme)
    }

    private let quickSuggestions: [String] = [
        "Never use em-dashes.",
        "Format action items as bullet lists.",
        "Use British English spelling.",
        "Keep contractions natural.",
        "Spell out numbers under ten.",
    ]

    var body: some View {
        VStack(spacing: 0) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(quickSuggestions, id: \.self) { suggestion in
                        let isIncluded = viewModel.config.customInstructions.localizedCaseInsensitiveContains(suggestion)
                        Button {
                            toggleSuggestion(suggestion)
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: isIncluded ? "checkmark" : "plus")
                                    .font(.caption2.weight(.bold))
                                Text(suggestion)
                                    .font(.caption.weight(.semibold))
                            }
                            .padding(.horizontal, 11)
                            .padding(.vertical, 7)
                            .background(
                                isIncluded
                                    ? AnyShapeStyle(palette.accent)
                                    : AnyShapeStyle(palette.keyGradient),
                                in: Capsule()
                            )
                            .overlay(
                                Capsule()
                                    .strokeBorder(
                                        isIncluded ? Color.clear : palette.cardBorder,
                                        lineWidth: 1
                                    )
                            )
                            .foregroundStyle(isIncluded ? palette.accentForeground : palette.keyInk)
                        }
                        .buttonStyle(TactilePressStyle(travel: 1))
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
            }
            .background(palette.chassisTop)

            Divider()

            ZStack(alignment: .topLeading) {
                TextEditor(text: $viewModel.config.customInstructions)
                    .focused($isEditorFocused)
                    .font(.body)
                    .foregroundStyle(.white)
                    .tint(palette.accentHighlight)
                    .scrollContentBackground(.hidden)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)

                if viewModel.config.customInstructions.isEmpty {
                    Text("Write plain-English style preferences (e.g. \"Never use em-dashes. Keep tone friendly and direct.\").\n\nClear Dictation safely wraps your instructions so output formatting and self-corrections never break.")
                        .font(.body)
                        .foregroundStyle(Color.white.opacity(0.35))
                        .padding(.horizontal, 19)
                        .padding(.vertical, 18)
                        .allowsHitTesting(false)
                }
            }
            .background(palette.oledBackground)

            Divider()

            HStack {
                Text("\(viewModel.config.customInstructions.count.formatted()) CHARS")
                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                    .foregroundStyle(palette.inkSecondary)
                Spacer()
                Button("Clear", role: .destructive) {
                    viewModel.clearCustomInstructions()
                }
                .font(.caption.weight(.bold))
                .disabled(!viewModel.hasCustomInstructions)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .background(palette.chassisBottom)
        }
        .navigationTitle("Custom Instructions")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.hidden, for: .tabBar)
        .toolbar {
            if isEditorFocused {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") {
                        isEditorFocused = false
                    }
                    .fontWeight(.semibold)
                }
            }
        }
        .onChange(of: viewModel.config.customInstructions) { _, _ in
            viewModel.saveConfig()
        }
    }

    private func toggleSuggestion(_ suggestion: String) {
        let current = viewModel.config.customInstructions.trimmingCharacters(in: .whitespacesAndNewlines)
        if let range = viewModel.config.customInstructions.range(of: suggestion, options: .caseInsensitive) {
            var updated = viewModel.config.customInstructions
            updated.removeSubrange(range)
            viewModel.config.customInstructions = updated
                .components(separatedBy: .newlines)
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }
                .joined(separator: "\n")
        } else if current.isEmpty {
            viewModel.config.customInstructions = suggestion
        } else {
            viewModel.config.customInstructions = "\(current)\n\(suggestion)"
        }
        viewModel.saveConfig()
    }
}

private struct CorePromptInspectorSheet: View {
    let palette: TactilePalette
    let onCopy: () -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    TactileRaisedCard(palette: palette, cornerRadius: 14) {
                        HStack(spacing: 8) {
                            Image(systemName: "lock.shield.fill")
                                .foregroundStyle(palette.accent)
                            Text("Managed by Clear Dictation to guarantee self-corrections, prompt-injection safety, and clean <output> tag extraction.")
                                .font(.footnote)
                                .foregroundStyle(palette.inkSecondary)
                        }
                        .padding(12)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }

                    TactileOLEDContainer(palette: palette, cornerRadius: 16) {
                        Text(ClearDictationConstants.defaultSystemPrompt)
                            .font(.system(.caption, design: .monospaced))
                            .foregroundStyle(.white.opacity(0.92))
                            .textSelection(.enabled)
                            .padding(14)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .padding(16)
            }
            .background(palette.chassisGradient.ignoresSafeArea())
            .navigationTitle("Core Engine Prompt")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        onCopy()
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "doc.on.doc")
                            Text("Copy")
                        }
                        .font(.subheadline)
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                        .fontWeight(.semibold)
                }
            }
        }
    }
}

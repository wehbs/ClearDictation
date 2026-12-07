import ClearDictationKit
import SwiftUI

struct StyleView: View {
    @Bindable var viewModel: AppViewModel
    @Environment(\.colorScheme) private var colorScheme
    @State private var showCorePromptInspector = false

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    VStack(spacing: 8) {
                        HStack(spacing: 6) {
                            Text("Your")
                                .foregroundStyle(.primary)
                            Text("default style")
                                .foregroundStyle(CDTheme.emeraldAccent(colorScheme))
                        }
                        .font(CDTheme.serif(30, weight: .regular))

                        Text("Clear Dictation uses this style to polish every dictation before inserting it.")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 16)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.top, 8)

                    VStack(spacing: 12) {
                        ForEach(DictationStyle.allCases) { style in
                            StyleOptionCard(
                                style: style,
                                isSelected: viewModel.config.style == style,
                                onSelect: { viewModel.selectStyle(style) }
                            )
                        }
                    }

                    VStack(alignment: .leading, spacing: 10) {
                        Text("Customization")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 4)

                        NavigationLink {
                            CustomInstructionsEditorView(viewModel: viewModel)
                        } label: {
                            HStack(spacing: 12) {
                                Image(systemName: "slider.horizontal.below.square.and.square.filled")
                                    .font(.body.weight(.medium))
                                    .foregroundStyle(CDTheme.emeraldAccent(colorScheme))
                                    .frame(width: 34, height: 34)
                                    .background(
                                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                                            .fill(CDTheme.emeraldAccent(colorScheme).opacity(0.12))
                                    )

                                VStack(alignment: .leading, spacing: 3) {
                                    HStack(spacing: 6) {
                                        Text("Custom Instructions")
                                            .font(.subheadline.weight(.semibold))
                                            .foregroundStyle(.primary)

                                        if viewModel.hasCustomInstructions {
                                            CDStatusPill(text: "Active", color: CDTheme.emeraldAccent(colorScheme))
                                        }
                                    }

                                    Text(
                                        viewModel.hasCustomInstructions
                                            ? viewModel.config.customInstructions.trimmingCharacters(in: .whitespacesAndNewlines)
                                            : "Add rules like \"No em-dashes\" or \"Use UK spelling\""
                                    )
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(2)
                                }

                                Spacer()

                                Image(systemName: "chevron.right")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.tertiary)
                            }
                            .padding(14)
                            .background(
                                RoundedRectangle(cornerRadius: 18, style: .continuous)
                                    .fill(CDTheme.cardBackground(colorScheme))
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 18, style: .continuous)
                                    .strokeBorder(CDTheme.cardBorder(colorScheme), lineWidth: 1)
                            )
                        }
                        .buttonStyle(.plain)

                        Button {
                            showCorePromptInspector = true
                        } label: {
                            HStack(spacing: 10) {
                                Image(systemName: "lock.shield")
                                    .font(.subheadline.weight(.medium))
                                    .foregroundStyle(.secondary)

                                VStack(alignment: .leading, spacing: 2) {
                                    Text("Inspect Core Engine Prompt")
                                        .font(.footnote.weight(.medium))
                                        .foregroundStyle(.secondary)
                                    Text("Read-only · App-managed rules & output formatting")
                                        .font(.caption2)
                                        .foregroundStyle(.tertiary)
                                }

                                Spacer()

                                Image(systemName: "chevron.right")
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(.tertiary)
                            }
                            .padding(.horizontal, 14)
                            .padding(.vertical, 11)
                            .background(
                                RoundedRectangle(cornerRadius: 14, style: .continuous)
                                    .fill(CDTheme.subtleSurface(colorScheme))
                            )
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(.top, 4)
                }
                .padding(.horizontal, 18)
                .padding(.bottom, 28)
            }
            .background(CDTheme.canvasBackground(colorScheme).ignoresSafeArea())
            .navigationTitle("Style")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    CDSettingsGearButton(showIndicator: !viewModel.areKeysConfigured) {
                        viewModel.isSettingsPresented = true
                    }
                }
            }
            .sheet(isPresented: $showCorePromptInspector) {
                CorePromptInspectorSheet(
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

private struct StyleOptionCard: View {
    let style: DictationStyle
    let isSelected: Bool
    let onSelect: () -> Void

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        Button(action: onSelect) {
            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .top) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(style.displayName)
                            .font(.headline)
                            .foregroundStyle(.primary)
                        Text(style.subtitle)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    Spacer()

                    Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                        .font(.title3)
                        .foregroundStyle(isSelected ? CDTheme.emeraldAccent(colorScheme) : Color.secondary.opacity(0.35))
                }

                HStack(alignment: .top, spacing: 10) {
                    Circle()
                        .fill(CDTheme.emeraldAccent(colorScheme).opacity(0.18))
                        .frame(width: 24, height: 24)
                        .overlay(
                            Image(systemName: "waveform")
                                .font(.system(size: 10, weight: .bold))
                                .foregroundStyle(CDTheme.emeraldAccent(colorScheme))
                        )

                    Text(style.exampleText)
                        .font(.footnote)
                        .foregroundStyle(.primary.opacity(0.88))
                        .multilineTextAlignment(.leading)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(11)
                .background(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(CDTheme.subtleSurface(colorScheme))
                )
            }
            .padding(16)
            .background(
                RoundedRectangle(cornerRadius: 20, style: .continuous)
                    .fill(CDTheme.cardBackground(colorScheme))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 20, style: .continuous)
                    .strokeBorder(
                        isSelected ? CDTheme.emeraldAccent(colorScheme) : CDTheme.cardBorder(colorScheme),
                        lineWidth: isSelected ? 1.5 : 1
                    )
            )
        }
        .buttonStyle(.plain)
    }
}

struct CustomInstructionsEditorView: View {
    @Bindable var viewModel: AppViewModel
    @FocusState private var isEditorFocused: Bool
    @Environment(\.colorScheme) private var colorScheme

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
                                    .font(.caption.weight(.medium))
                            }
                            .padding(.horizontal, 11)
                            .padding(.vertical, 7)
                            .background(
                                isIncluded
                                    ? CDTheme.emeraldAccent(colorScheme)
                                    : CDTheme.cardBackground(colorScheme),
                                in: Capsule()
                            )
                            .overlay(
                                Capsule()
                                    .strokeBorder(
                                        isIncluded ? Color.clear : CDTheme.cardBorder(colorScheme),
                                        lineWidth: 1
                                    )
                            )
                            .foregroundStyle(isIncluded ? .white : .primary)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
            }
            .background(CDTheme.canvasBackground(colorScheme))

            Divider()

            ZStack(alignment: .topLeading) {
                TextEditor(text: $viewModel.config.customInstructions)
                    .focused($isEditorFocused)
                    .font(.body)
                    .scrollContentBackground(.hidden)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)

                if viewModel.config.customInstructions.isEmpty {
                    Text("Write plain-English style preferences (e.g. \"Never use em-dashes. Keep tone friendly and direct.\").\n\nClear Dictation safely wraps your instructions so output formatting and self-corrections never break.")
                        .font(.body)
                        .foregroundStyle(.tertiary)
                        .padding(.horizontal, 19)
                        .padding(.vertical, 18)
                        .allowsHitTesting(false)
                }
            }
            .background(CDTheme.cardBackground(colorScheme))

            Divider()

            HStack {
                Text("\(viewModel.config.customInstructions.count.formatted()) characters")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Clear", role: .destructive) {
                    viewModel.clearCustomInstructions()
                }
                .font(.caption.weight(.semibold))
                .disabled(!viewModel.hasCustomInstructions)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .background(CDTheme.canvasBackground(colorScheme))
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
    let onCopy: () -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    HStack(spacing: 8) {
                        Image(systemName: "lock.shield.fill")
                            .foregroundStyle(CDTheme.emeraldAccent(colorScheme))
                        Text("Managed by Clear Dictation to guarantee self-corrections, prompt-injection safety, and clean <output> tag extraction.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .fill(CDTheme.subtleSurface(colorScheme))
                    )

                    Text(ClearDictationConstants.defaultSystemPrompt)
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(.primary)
                        .textSelection(.enabled)
                        .padding(14)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(
                            RoundedRectangle(cornerRadius: 14, style: .continuous)
                                .fill(CDTheme.cardBackground(colorScheme))
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 14, style: .continuous)
                                .strokeBorder(CDTheme.cardBorder(colorScheme), lineWidth: 1)
                        )
                }
                .padding(16)
            }
            .background(CDTheme.canvasBackground(colorScheme).ignoresSafeArea())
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

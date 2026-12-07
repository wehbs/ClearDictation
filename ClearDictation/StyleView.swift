import ClearDictationKit
import SwiftUI

struct StyleView: View {
    @Bindable var viewModel: AppViewModel
    @Environment(\.colorScheme) private var colorScheme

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
                        ForEach(DictationStylePreset.all) { preset in
                            let isSelected = viewModel.config.systemPrompt == preset.prompt
                            StyleOptionCard(
                                preset: preset,
                                isSelected: isSelected,
                                onSelect: { viewModel.applyStylePreset(preset) }
                            )
                        }
                    }

                    VStack(alignment: .leading, spacing: 8) {
                        Text("Advanced")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 4)

                        NavigationLink {
                            SystemPromptEditorView(viewModel: viewModel)
                        } label: {
                            HStack(spacing: 12) {
                                Image(systemName: "terminal")
                                    .font(.body.weight(.medium))
                                    .foregroundStyle(CDTheme.emeraldAccent(colorScheme))
                                    .frame(width: 34, height: 34)
                                    .background(
                                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                                            .fill(CDTheme.emeraldAccent(colorScheme).opacity(0.12))
                                    )

                                VStack(alignment: .leading, spacing: 3) {
                                    HStack(spacing: 6) {
                                        Text("Edit System Prompt")
                                            .font(.subheadline.weight(.semibold))
                                            .foregroundStyle(.primary)

                                        if viewModel.activeStylePreset == nil {
                                            CDStatusPill(text: "Custom", color: CDTheme.emeraldAccent(colorScheme))
                                        }
                                    }

                                    Text("\(viewModel.config.systemPrompt.count.formatted()) characters · Full-screen editor")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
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
        }
    }
}

private struct StyleOptionCard: View {
    let preset: DictationStylePreset
    let isSelected: Bool
    let onSelect: () -> Void

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        Button(action: onSelect) {
            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .top) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(preset.title)
                            .font(.headline)
                            .foregroundStyle(.primary)
                        Text(preset.subtitle)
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

                    Text(preset.exampleText)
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

struct SystemPromptEditorView: View {
    @Bindable var viewModel: AppViewModel
    @FocusState private var isEditorFocused: Bool
    @State private var showResetConfirmation = false
    @Environment(\.colorScheme) private var colorScheme

    private var isPromptDefault: Bool {
        viewModel.config.systemPrompt == ClearDictationConstants.defaultSystemPrompt
    }

    var body: some View {
        VStack(spacing: 0) {
            TextEditor(text: $viewModel.config.systemPrompt)
                .focused($isEditorFocused)
                .font(.system(.callout, design: .monospaced))
                .scrollContentBackground(.hidden)
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .background(CDTheme.cardBackground(colorScheme))

            Divider()

            HStack {
                Text("\(viewModel.config.systemPrompt.count.formatted()) characters")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Reset to Default", role: .destructive) {
                    showResetConfirmation = true
                }
                .font(.caption.weight(.semibold))
                .disabled(isPromptDefault)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .background(CDTheme.canvasBackground(colorScheme))
        }
        .navigationTitle("System Prompt")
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
        .confirmationDialog(
            "Reset System Prompt?",
            isPresented: $showResetConfirmation,
            titleVisibility: .visible
        ) {
            Button("Reset to Default", role: .destructive) {
                viewModel.resetSystemPromptToDefault()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This replaces your custom system prompt with Clear Dictation's built-in Natural Clean prompt.")
        }
        .onChange(of: viewModel.config.systemPrompt) { _, _ in
            viewModel.saveConfig()
        }
    }
}

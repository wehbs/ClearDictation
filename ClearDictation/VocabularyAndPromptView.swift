import ClearDictationKit
import SwiftUI

private struct VocabularyEditTarget: Identifiable {
    let id = UUID()
    let originalTerm: String?
    let initialTerm: String
    let initialRule: String
}

private struct PromptPreset: Identifiable {
    let id: String
    let title: String
    let subtitle: String
    let prompt: String

    static let all: [PromptPreset] = [
        PromptPreset(
            id: "default",
            title: "Default Clean",
            subtitle: "Self-corrections, filler removal, natural voice",
            prompt: ClearDictationConstants.defaultSystemPrompt
        ),
        PromptPreset(
            id: "concise",
            title: "Concise Chat",
            subtitle: "Tighter phrasing for Messages & Slack",
            prompt: ClearDictationConstants.defaultSystemPrompt
                + "\nADDITIONAL STYLE:\nKeep phrasing tight and conversational for chat apps (Messages, Slack, WhatsApp). Preserve the speaker's exact intent while trimming rambling phrasing."
        ),
        PromptPreset(
            id: "formal",
            title: "Polished Email",
            subtitle: "Clear structure & professional punctuation",
            prompt: ClearDictationConstants.defaultSystemPrompt
                + "\nADDITIONAL STYLE:\nUse clear paragraph breaks, crisp grammar, and polished punctuation suited for professional email or notes while keeping the speaker's voice."
        ),
    ]
}

struct VocabularyAndPromptView: View {
    @Bindable var viewModel: AppViewModel

    @State private var editTarget: VocabularyEditTarget?
    @State private var searchText = ""
    @State private var showResetVocabConfirmation = false

    private var entries: [(term: String, rule: String)] {
        let all = viewModel.sortedVocabularyEntries
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return all }
        return all.filter {
            $0.term.localizedCaseInsensitiveContains(query) ||
            $0.rule.localizedCaseInsensitiveContains(query)
        }
    }

    private var activePresetTitle: String {
        if let match = PromptPreset.all.first(where: { $0.prompt == viewModel.config.systemPrompt }) {
            return match.title
        }
        return "Custom"
    }

    private var isVocabDefault: Bool {
        viewModel.config.vocabulary == ClearDictationConstants.defaultVocabulary
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    if viewModel.sortedVocabularyEntries.isEmpty {
                        Text("No custom terms yet. Add names, acronyms, or domain terms so Whisper and cleanup spell them accurately.")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .padding(.vertical, 4)
                    } else if entries.isEmpty {
                        Text("No vocabulary terms match \"\(searchText)\".")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .padding(.vertical, 4)
                    } else {
                        ForEach(entries, id: \.term) { entry in
                            Button {
                                editTarget = VocabularyEditTarget(
                                    originalTerm: entry.term,
                                    initialTerm: entry.term,
                                    initialRule: entry.rule
                                )
                            } label: {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(entry.term)
                                        .font(.headline)
                                        .foregroundStyle(.primary)

                                    if !entry.rule.isEmpty {
                                        Text(entry.rule)
                                            .font(.subheadline)
                                            .foregroundStyle(.secondary)
                                            .lineLimit(2)
                                    }
                                }
                                .padding(.vertical, 2)
                            }
                            .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                                Button(role: .destructive) {
                                    viewModel.deleteVocabularyTerm(entry.term)
                                } label: {
                                    Label("Delete", systemImage: "trash")
                                }
                            }
                        }
                    }

                    Button {
                        editTarget = VocabularyEditTarget(
                            originalTerm: nil,
                            initialTerm: "",
                            initialRule: ""
                        )
                    } label: {
                        Label("Add Term", systemImage: "plus.circle.fill")
                    }
                } header: {
                    HStack {
                        Text("Custom Vocabulary")
                        Spacer()
                        Text("\(entries.count)")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                } footer: {
                    if !isVocabDefault {
                        HStack {
                            Text("Tap a term to edit or swipe left to delete.")
                            Spacer()
                            Button("Reset Defaults") {
                                showResetVocabConfirmation = true
                            }
                            .font(.caption.weight(.medium))
                        }
                    } else {
                        Text("Tap a term to edit or swipe left to delete.")
                    }
                }

                Section {
                    NavigationLink {
                        SystemPromptEditorView(viewModel: viewModel)
                    } label: {
                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                Text("Edit System Prompt")
                                    .font(.headline)
                                    .foregroundStyle(.primary)
                                Spacer()
                                Text(activePresetTitle)
                                    .font(.caption2.weight(.semibold))
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 3)
                                    .background(Color.accentColor.opacity(0.14), in: Capsule())
                                    .foregroundStyle(Color.accentColor)
                            }

                            Text(viewModel.config.systemPrompt)
                                .font(.caption.monospaced())
                                .foregroundStyle(.secondary)
                                .lineLimit(3)

                            Text("\(viewModel.config.systemPrompt.count) characters · Tap for presets & full-screen editor")
                                .font(.caption2)
                                .foregroundStyle(.tertiary)
                                .padding(.top, 2)
                        }
                        .padding(.vertical, 4)
                    }
                } header: {
                    Text("System Prompt")
                } footer: {
                    Text("Sent as the cleanup LLM system instruction. Keep the <output>...</output> wrapping rule so the keyboard extracts clean text.")
                }
            }
            .searchable(text: $searchText, prompt: "Search vocabulary")
            .navigationTitle("Prompt & Vocab")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        editTarget = VocabularyEditTarget(
                            originalTerm: nil,
                            initialTerm: "",
                            initialRule: ""
                        )
                    } label: {
                        Image(systemName: "plus")
                    }
                    .accessibilityLabel("Add vocabulary term")
                }
            }
            .sheet(item: $editTarget) { target in
                VocabularyEditorSheet(
                    isEditing: target.originalTerm != nil,
                    initialTerm: target.initialTerm,
                    initialRule: target.initialRule,
                    onSave: { term, rule in
                        viewModel.upsertVocabularyTerm(
                            originalTerm: target.originalTerm,
                            term: term,
                            rule: rule
                        )
                    }
                )
            }
            .confirmationDialog(
                "Reset Custom Vocabulary?",
                isPresented: $showResetVocabConfirmation,
                titleVisibility: .visible
            ) {
                Button("Reset to Defaults", role: .destructive) {
                    viewModel.resetVocabularyToDefaults()
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("This will restore the default vocabulary terms and remove custom additions.")
            }
        }
    }
}

private struct SystemPromptEditorView: View {
    @Bindable var viewModel: AppViewModel
    @FocusState private var isEditorFocused: Bool
    @State private var showResetConfirmation = false

    private var isPromptDefault: Bool {
        viewModel.config.systemPrompt == ClearDictationConstants.defaultSystemPrompt
    }

    var body: some View {
        VStack(spacing: 0) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(PromptPreset.all) { preset in
                        let isSelected = viewModel.config.systemPrompt == preset.prompt
                        Button {
                            viewModel.config.systemPrompt = preset.prompt
                            viewModel.saveConfig()
                        } label: {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(preset.title)
                                    .font(.caption.weight(.semibold))
                                Text(preset.subtitle)
                                    .font(.caption2)
                                    .opacity(isSelected ? 0.9 : 0.7)
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8)
                            .background(
                                isSelected ? Color.accentColor : Color(.secondarySystemGroupedBackground),
                                in: RoundedRectangle(cornerRadius: 12, style: .continuous)
                            )
                            .foregroundStyle(isSelected ? .white : .primary)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
            }
            .background(Color(.systemGroupedBackground))

            Divider()

            TextEditor(text: $viewModel.config.systemPrompt)
                .focused($isEditorFocused)
                .font(.system(.callout, design: .monospaced))
                .padding(.horizontal, 12)
                .padding(.vertical, 8)

            Divider()

            HStack {
                Text("\(viewModel.config.systemPrompt.count) characters")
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
            .padding(.vertical, 10)
            .background(Color(.systemGroupedBackground))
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
            Text("This will replace your custom system prompt with Clear Dictation's built-in default prompt.")
        }
        .onChange(of: viewModel.config.systemPrompt) { _, _ in
            viewModel.saveConfig()
        }
    }
}

private struct VocabularyEditorSheet: View {
    let isEditing: Bool
    let onSave: (String, String) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var term: String
    @State private var rule: String

    init(
        isEditing: Bool,
        initialTerm: String,
        initialRule: String,
        onSave: @escaping (String, String) -> Void
    ) {
        self.isEditing = isEditing
        self.onSave = onSave
        self._term = State(initialValue: initialTerm)
        self._rule = State(initialValue: initialRule)
    }

    private var canSave: Bool {
        !term.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Term") {
                    TextField("e.g. ClearDictation, Supabase, Shamir", text: $term)
                        .autocorrectionDisabled()
                }

                Section {
                    TextField("Spelling hint, acronym expansion, or usage rule", text: $rule, axis: .vertical)
                        .lineLimit(3...6)
                } header: {
                    Text("Context / Rule")
                } footer: {
                    Text("Explain how this term should be spelled, capitalized, or interpreted during cleanup.")
                }
            }
            .navigationTitle(isEditing ? "Edit Term" : "Add Term")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        dismiss()
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        onSave(term, rule)
                        dismiss()
                    }
                    .disabled(!canSave)
                }
            }
        }
        .presentationDetents([.medium])
    }
}

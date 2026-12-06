import ClearDictationKit
import SwiftUI

private struct VocabularyEditTarget: Identifiable {
    let id = UUID()
    let originalTerm: String?
    let initialTerm: String
    let initialRule: String
}

struct VocabularyAndPromptView: View {
    @Bindable var viewModel: AppViewModel

    @State private var editTarget: VocabularyEditTarget?
    @State private var showResetPromptConfirmation = false
    @State private var showResetVocabConfirmation = false

    private var entries: [(term: String, rule: String)] {
        viewModel.sortedVocabularyEntries
    }

    private var isPromptDefault: Bool {
        viewModel.config.systemPrompt == ClearDictationConstants.defaultSystemPrompt
    }

    private var isVocabDefault: Bool {
        viewModel.config.vocabulary == ClearDictationConstants.defaultVocabulary
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    if entries.isEmpty {
                        Text("No custom terms yet. Add names, acronyms, or domain terms so Whisper and cleanup spell them accurately.")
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
                    TextEditor(text: $viewModel.config.systemPrompt)
                        .font(.system(.callout, design: .monospaced))
                        .frame(minHeight: 240)
                        .scrollContentBackground(.hidden)
                        .padding(.vertical, 4)

                    HStack {
                        Text("\(viewModel.config.systemPrompt.count) characters")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)

                        Spacer()

                        Button("Reset to Default", role: .destructive) {
                            showResetPromptConfirmation = true
                        }
                        .font(.caption.weight(.semibold))
                        .disabled(isPromptDefault)
                    }
                } header: {
                    Text("System Prompt")
                } footer: {
                    Text("Sent as the cleanup LLM system instruction. Keep the <output>...</output> wrapping instruction so the keyboard extracts clean text.")
                }
            }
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
                "Reset System Prompt?",
                isPresented: $showResetPromptConfirmation,
                titleVisibility: .visible
            ) {
                Button("Reset to Default", role: .destructive) {
                    viewModel.resetSystemPromptToDefault()
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("This will replace your custom system prompt with Clear Dictation's built-in default prompt.")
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
            .onChange(of: viewModel.config.systemPrompt) { _, _ in
                viewModel.saveConfig()
            }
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

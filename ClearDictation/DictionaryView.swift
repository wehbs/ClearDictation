import ClearDictationKit
import SwiftUI

private struct DictionaryEditTarget: Identifiable {
    let id = UUID()
    let originalTerm: String?
    let initialTerm: String
    let initialRule: String
}

struct DictionaryView: View {
    @Bindable var viewModel: AppViewModel

    @Environment(\.colorScheme) private var colorScheme
    @State private var searchText = ""
    @State private var editTarget: DictionaryEditTarget?

    private var allEntries: [(term: String, rule: String)] {
        viewModel.sortedVocabularyEntries
    }

    private var filteredEntries: [(term: String, rule: String)] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return allEntries }
        return allEntries.filter {
            $0.term.localizedCaseInsensitiveContains(query)
                || $0.rule.localizedCaseInsensitiveContains(query)
        }
    }

    var body: some View {
        NavigationStack {
            ZStack(alignment: .bottomTrailing) {
                Group {
                    if allEntries.isEmpty {
                        emptyState
                    } else {
                        List {
                            Section {
                                if filteredEntries.isEmpty {
                                    Text("No terms match \"\(searchText)\".")
                                        .font(.subheadline)
                                        .foregroundStyle(.secondary)
                                        .listRowBackground(CDTheme.cardBackground(colorScheme))
                                } else {
                                    ForEach(filteredEntries, id: \.term) { entry in
                                        Button {
                                            editTarget = DictionaryEditTarget(
                                                originalTerm: entry.term,
                                                initialTerm: entry.term,
                                                initialRule: entry.rule
                                            )
                                        } label: {
                                            VStack(alignment: .leading, spacing: 4) {
                                                if entry.rule.isEmpty {
                                                    Text(entry.term)
                                                        .font(.body.weight(.medium))
                                                        .foregroundStyle(.primary)
                                                } else {
                                                    HStack(spacing: 6) {
                                                        Text(entry.term)
                                                            .font(.body.weight(.semibold))
                                                            .foregroundStyle(.primary)
                                                        Image(systemName: "arrow.right")
                                                            .font(.caption2.weight(.semibold))
                                                            .foregroundStyle(.tertiary)
                                                        Text(entry.rule)
                                                            .font(.subheadline)
                                                            .foregroundStyle(.secondary)
                                                            .lineLimit(1)
                                                    }
                                                }
                                            }
                                            .padding(.vertical, 4)
                                            .frame(maxWidth: .infinity, alignment: .leading)
                                        }
                                        .buttonStyle(.plain)
                                        .listRowBackground(CDTheme.cardBackground(colorScheme))
                                        .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                                            Button(role: .destructive) {
                                                viewModel.deleteVocabularyTerm(entry.term)
                                            } label: {
                                                Label("Delete", systemImage: "trash")
                                            }
                                        }
                                    }
                                }
                            } header: {
                                Text("Your words (\(filteredEntries.count))")
                                    .font(.subheadline.weight(.medium))
                                    .foregroundStyle(.secondary)
                                    .textCase(nil)
                            } footer: {
                                Text("Whisper and the cleanup LLM use these terms to nail names, acronyms, and brand spellings.")
                            }
                        }
                        .listStyle(.insetGrouped)
                        .scrollContentBackground(.hidden)
                        .background(CDTheme.canvasBackground(colorScheme))
                        .searchable(text: $searchText, prompt: "Search dictionary")
                    }
                }

                // Floating + quick-add button (shown once dictionary has terms; empty state has primary CTA)
                if !allEntries.isEmpty {
                    Button {
                        editTarget = DictionaryEditTarget(originalTerm: nil, initialTerm: "", initialRule: "")
                    } label: {
                        Image(systemName: "plus")
                            .font(.system(size: 22, weight: .semibold))
                            .foregroundStyle(CDTheme.primaryButtonForeground(colorScheme))
                            .frame(width: 54, height: 54)
                            .background(
                                Circle()
                                    .fill(CDTheme.primaryButtonFill(colorScheme))
                                    .shadow(color: .black.opacity(0.22), radius: 10, y: 5)
                            )
                    }
                    .buttonStyle(.plain)
                    .padding(.trailing, 20)
                    .padding(.bottom, 18)
                    .accessibilityLabel("Add dictionary term")
                }
            }
            .navigationTitle("Dictionary")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    CDSettingsGearButton(showIndicator: !viewModel.areKeysConfigured) {
                        viewModel.isSettingsPresented = true
                    }
                }
            }
            .sheet(item: $editTarget) { target in
                DictionaryTermSheet(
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
        }
    }

    private var emptyState: some View {
        VStack(spacing: 18) {
            Spacer()

            Image(systemName: "text.book.closed")
                .font(.system(size: 38, weight: .light))
                .foregroundStyle(CDTheme.emeraldAccent(colorScheme))

            VStack(spacing: 8) {
                Text("Personal Dictionary")
                    .font(CDTheme.serif(28, weight: .regular))
                    .foregroundStyle(.primary)

                Text("Add names, acronyms, or domain terms so Clear Dictation spells them right every time.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 28)
            }

            Button {
                editTarget = DictionaryEditTarget(originalTerm: nil, initialTerm: "", initialRule: "")
            } label: {
                Text("Add your first word")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(CDTheme.primaryButtonForeground(colorScheme))
                    .padding(.horizontal, 24)
                    .padding(.vertical, 13)
                    .background(
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .fill(CDTheme.primaryButtonFill(colorScheme))
                    )
            }
            .buttonStyle(.plain)
            .padding(.top, 4)

            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(CDTheme.canvasBackground(colorScheme).ignoresSafeArea())
    }
}

private struct DictionaryTermSheet: View {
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
                Section("Target Spelling") {
                    TextField("e.g. Oso, Supabase, T3 Code", text: $term)
                        .autocorrectionDisabled()
                }

                Section {
                    TextField("When to use it or phonetic hint (optional)", text: $rule, axis: .vertical)
                        .lineLimit(3...6)
                } header: {
                    Text("Context / Rule")
                } footer: {
                    Text("Example: \"My dog's name (sounds like 'also')\" helps the cleanup model pick the right spelling from context.")
                }
            }
            .navigationTitle(isEditing ? "Edit Word" : "Add Word")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        onSave(term, rule)
                        dismiss()
                    }
                    .fontWeight(.semibold)
                    .disabled(!canSave)
                }
            }
        }
        .presentationDetents([.medium])
    }
}

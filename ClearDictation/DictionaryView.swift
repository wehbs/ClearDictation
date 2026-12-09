import ClearDictationKit
import SwiftUI

struct DictionaryView: View {
    @Bindable var viewModel: AppViewModel

    @State private var searchText = ""
    @State private var isAddingWord = false
    @State private var editingEntry: DictionaryEntryItem?
    @State private var showResetConfirmation = false

    private var filteredEntries: [DictionaryEntryItem] {
        let entries = viewModel.sortedVocabularyEntries.map {
            DictionaryEntryItem(term: $0.term, rule: $0.rule)
        }
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return entries }
        return entries.filter {
            $0.term.localizedCaseInsensitiveContains(query) || $0.rule.localizedCaseInsensitiveContains(query)
        }
    }

    var body: some View {
        PlainPageScaffold(title: "Dictionary") {
            PlainCard {
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 14))
                        .foregroundStyle(AppTheme.textFaint)

                    TextField(
                        "",
                        text: $searchText,
                        prompt: Text("Search terms or context…").foregroundStyle(AppTheme.textFaint)
                    )
                    .font(.subheadline)
                    .foregroundStyle(AppTheme.textBase)

                    if !searchText.isEmpty {
                        Button {
                            searchText = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 14))
                                .foregroundStyle(AppTheme.textFaint)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 11)
            }

            PlainSectionFooter(text: "Names, spellings, emails, and context notes injected into cleanup and speech biasing.")

            if filteredEntries.isEmpty {
                PlainCard {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(viewModel.config.vocabulary.isEmpty ? "No dictionary terms yet" : "No matching terms")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(AppTheme.textBase)
                        Text("Tap + to add names, abbreviations, or phonetic hints.")
                            .font(.footnote)
                            .foregroundStyle(AppTheme.textMuted)
                    }
                    .padding(16)
                }
            } else {
                let entries = filteredEntries
                PlainCard {
                    ForEach(entries) { entry in
                        if entry.id != entries.first?.id {
                            PlainDivider()
                        }
                        Button {
                            editingEntry = DictionaryEntryItem(term: entry.term, rule: entry.rule)
                        } label: {
                            HStack(spacing: 12) {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(entry.term)
                                        .font(.body.weight(.medium))
                                        .foregroundStyle(AppTheme.textBase)
                                    if !entry.rule.isEmpty {
                                        Text(entry.rule)
                                            .font(.footnote)
                                            .foregroundStyle(AppTheme.textMuted)
                                            .lineLimit(2)
                                            .multilineTextAlignment(.leading)
                                    }
                                }
                                Spacer(minLength: 8)
                                Image(systemName: "chevron.right")
                                    .font(.system(size: 11, weight: .semibold))
                                    .foregroundStyle(AppTheme.textFaint)
                            }
                            .padding(.horizontal, 16)
                            .padding(.vertical, 12)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .contextMenu {
                            Button(role: .destructive) {
                                viewModel.deleteVocabularyTerm(entry.term)
                            } label: {
                                Label("Delete", systemImage: "trash")
                            }
                        }
                    }
                }
            }

            if !viewModel.config.vocabulary.isEmpty {
                Button {
                    showResetConfirmation = true
                } label: {
                    Text("Reset to defaults")
                        .font(.footnote.weight(.medium))
                        .foregroundStyle(AppTheme.textMuted)
                        .padding(.horizontal, 16)
                        .padding(.top, 4)
                }
                .buttonStyle(.plain)
            }
        }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    isAddingWord = true
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 16, weight: .semibold))
                }
                .accessibilityLabel("Add word")
            }
        }
        .sheet(isPresented: $isAddingWord) {
            DictionaryEditorSheet(
                title: "Add Word",
                initialTerm: "",
                initialRule: "",
                onSave: { term, rule in
                    viewModel.upsertVocabularyTerm(originalTerm: nil, term: term, rule: rule)
                },
                onDelete: nil
            )
            .preferredColorScheme(.dark)
        }
        .sheet(item: $editingEntry) { item in
            DictionaryEditorSheet(
                title: "Edit Word",
                initialTerm: item.term,
                initialRule: item.rule,
                onSave: { term, rule in
                    viewModel.upsertVocabularyTerm(originalTerm: item.term, term: term, rule: rule)
                },
                onDelete: {
                    viewModel.deleteVocabularyTerm(item.term)
                }
            )
            .preferredColorScheme(.dark)
        }
        .confirmationDialog("Reset Dictionary?", isPresented: $showResetConfirmation, titleVisibility: .visible) {
            Button("Reset to Defaults", role: .destructive) {
                viewModel.resetVocabularyToDefaults()
            }
            Button("Cancel", role: .cancel) {}
        }
    }
}

private struct DictionaryEntryItem: Identifiable {
    let term: String
    let rule: String
    var id: String { term }
}

private struct DictionaryEditorSheet: View {
    let title: String
    let initialTerm: String
    let initialRule: String
    let onSave: (String, String) -> Void
    let onDelete: (() -> Void)?

    @Environment(\.dismiss) private var dismiss
    @State private var term: String
    @State private var rule: String

    init(
        title: String,
        initialTerm: String,
        initialRule: String,
        onSave: @escaping (String, String) -> Void,
        onDelete: (() -> Void)?
    ) {
        self.title = title
        self.initialTerm = initialTerm
        self.initialRule = initialRule
        self.onSave = onSave
        self.onDelete = onDelete
        _term = State(initialValue: initialTerm)
        _rule = State(initialValue: initialRule)
    }

    private var canSave: Bool {
        !term.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        NavigationStack {
            PlainPageScaffold(title: title) {
                PlainSectionHeader(title: "Target Spelling")
                PlainCard {
                    TextField(
                        "",
                        text: $term,
                        prompt: Text("e.g. Oso, Shamir Wehbe, OpenClaw").foregroundStyle(AppTheme.textFaint)
                    )
                    .font(.body)
                    .foregroundStyle(AppTheme.textBase)
                    .autocorrectionDisabled()
                    .padding(16)
                }

                PlainSectionHeader(title: "Context / Rule")
                PlainCard {
                    TextField(
                        "",
                        text: $rule,
                        prompt: Text("When to use it or phonetic hint (optional)").foregroundStyle(AppTheme.textFaint),
                        axis: .vertical
                    )
                    .font(.subheadline)
                    .foregroundStyle(AppTheme.textBase)
                    .lineLimit(3...6)
                    .padding(16)
                }

                PlainSectionFooter(text: "Example: \"My dog's name (sounds like 'also')\" helps the cleanup model pick the right spelling from context.")

                if let onDelete {
                    Button {
                        onDelete()
                        dismiss()
                    } label: {
                        Text("Delete Word")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(AppTheme.danger)
                            .frame(maxWidth: .infinity)
                            .frame(height: 44)
                            .background(AppTheme.dangerSurface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .padding(.top, 8)
                }
            }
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
    }
}

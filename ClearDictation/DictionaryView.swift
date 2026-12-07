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

    private var palette: TactilePalette {
        TactilePalette.resolve(viewModel.config.colorway, systemScheme: colorScheme)
    }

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
                                        .foregroundStyle(palette.inkSecondary)
                                        .listRowBackground(palette.cardTop)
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
                                                HStack(spacing: 6) {
                                                    Text(entry.term)
                                                        .font(.system(.body, design: .monospaced).weight(.bold))
                                                        .foregroundStyle(palette.inkPrimary)

                                                    if !entry.rule.isEmpty {
                                                        Image(systemName: "arrow.right")
                                                            .font(.caption2.weight(.bold))
                                                            .foregroundStyle(palette.accent)
                                                        Text(entry.rule)
                                                            .font(.subheadline)
                                                            .foregroundStyle(palette.inkSecondary)
                                                            .lineLimit(1)
                                                    }
                                                }
                                            }
                                            .padding(.vertical, 5)
                                            .frame(maxWidth: .infinity, alignment: .leading)
                                        }
                                        .buttonStyle(.plain)
                                        .listRowBackground(palette.cardTop)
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
                                Text("CUSTOM LEXICON · \(filteredEntries.count) TERMS")
                                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                                    .tracking(0.8)
                                    .foregroundStyle(palette.inkSecondary)
                            } footer: {
                                Text("Whisper and the cleanup model use these terms to nail names, acronyms, and brand spellings.")
                                    .foregroundStyle(palette.inkSecondary)
                            }
                        }
                        .listStyle(.insetGrouped)
                        .scrollContentBackground(.hidden)
                        .background(palette.chassisGradient.ignoresSafeArea())
                        .searchable(text: $searchText, prompt: "Search dictionary")
                    }
                }

                // Tactile physical vermilion + button
                if !allEntries.isEmpty {
                    Button {
                        editTarget = DictionaryEditTarget(originalTerm: nil, initialTerm: "", initialRule: "")
                    } label: {
                        Image(systemName: "plus")
                            .font(.system(size: 22, weight: .bold))
                            .foregroundStyle(palette.accentForeground)
                            .frame(width: 56, height: 56)
                            .background(
                                ZStack {
                                    Circle()
                                        .fill(palette.accentDeep)
                                        .offset(y: 3)
                                    Circle()
                                        .fill(palette.accentGradient)
                                        .overlay(
                                            Circle()
                                                .strokeBorder(
                                                    LinearGradient(
                                                        colors: [Color.white.opacity(0.45), .clear],
                                                        startPoint: .top,
                                                        endPoint: .bottom
                                                    ),
                                                    lineWidth: 1.2
                                                )
                                        )
                                }
                            )
                            .shadow(color: palette.accent.opacity(0.38), radius: 12, y: 6)
                    }
                    .buttonStyle(TactilePressStyle())
                    .padding(.trailing, 20)
                    .padding(.bottom, 18)
                    .accessibilityLabel("Add dictionary term")
                }
            }
            .navigationTitle("Dictionary")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    CDSettingsGearButton(showIndicator: !viewModel.areKeysConfigured, palette: palette) {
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

            TactileOLEDContainer(palette: palette, cornerRadius: 20) {
                VStack(spacing: 10) {
                    TactileLED(color: palette.accent, size: 8)
                    Text("PERSONAL LEXICON")
                        .font(.system(size: 13, weight: .bold, design: .monospaced))
                        .tracking(1.0)
                        .foregroundStyle(.white)
                    Text("Add names, acronyms, or domain terms so Clear Dictation spells them right every time.")
                        .font(.footnote)
                        .foregroundStyle(Color.white.opacity(0.7))
                        .multilineTextAlignment(.center)
                }
                .padding(22)
            }
            .padding(.horizontal, 24)

            Button {
                editTarget = DictionaryEditTarget(originalTerm: nil, initialTerm: "", initialRule: "")
            } label: {
                TactileAccentButtonLabel(
                    title: "Add Your First Word",
                    trailingIcon: "plus",
                    palette: palette
                )
            }
            .buttonStyle(TactilePressStyle())
            .padding(.horizontal, 24)

            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(palette.chassisGradient.ignoresSafeArea())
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
                        .font(.system(.body, design: .monospaced))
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

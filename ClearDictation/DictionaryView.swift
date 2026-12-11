import ClearDictationKit
import SwiftUI

struct DictionaryView: View {
    @Bindable var viewModel: AppViewModel

    @State private var selection: DictionarySelection = .general
    @State private var searchText = ""
    @State private var isAddingWord = false
    @State private var editingEntry: DictionaryEntryItem?
    @State private var isAddingSnippet = false
    @State private var editingSnippet: DictationSnippet?
    @State private var isCreatingDictionary = false
    @State private var editingDictionary: CustomDictionary?
    @State private var showClearConfirmation = false

    private var isSnippetsSelected: Bool {
        effectiveSelection == .snippets
    }

    private var selectedCustomDictionary: CustomDictionary? {
        guard case .custom(let id) = selection else { return nil }
        return viewModel.customDictionary(for: id)
    }

    private var effectiveSelection: DictionarySelection {
        if case .custom(let id) = selection, viewModel.customDictionary(for: id) == nil {
            return .general
        }
        return selection
    }

    private var activeDictionaryName: String {
        if isSnippetsSelected { return "Snippets" }
        return selectedCustomDictionary?.name ?? "General"
    }

    private var filteredSnippets: [DictationSnippet] {
        let all = viewModel.sortedSnippets
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return all }
        return all.filter {
            $0.trigger.localizedCaseInsensitiveContains(query)
                || $0.expansion.localizedCaseInsensitiveContains(query)
        }
    }

    private var allEntriesInSelection: [DictionaryEntryItem] {
        viewModel.sortedVocabularyEntries(for: effectiveSelection).map {
            DictionaryEntryItem(term: $0.term, rule: $0.rule)
        }
    }

    private func filteredEntries(from allEntries: [DictionaryEntryItem]) -> [DictionaryEntryItem] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return allEntries }
        return allEntries.filter {
            $0.term.localizedCaseInsensitiveContains(query) || $0.rule.localizedCaseInsensitiveContains(query)
        }
    }

    private var moveDestinations: [(selection: DictionarySelection, name: String)] {
        var destinations: [(DictionarySelection, String)] = []
        if effectiveSelection != .general {
            destinations.append((.general, "General"))
        }
        for dictionary in viewModel.config.customDictionaries {
            let dest = DictionarySelection.custom(dictionary.id)
            if dest != effectiveSelection {
                destinations.append((dest, dictionary.name))
            }
        }
        return destinations
    }

    var body: some View {
        PlainPageScaffold(title: "Dictionary") {
            dictionarySelectorBar

            if let custom = selectedCustomDictionary {
                PlainCard {
                    Button {
                        editingDictionary = custom
                    } label: {
                        HStack(spacing: 12) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Linked Styles")
                                    .font(.subheadline.weight(.medium))
                                    .foregroundStyle(AppTheme.textBase)
                                Text(custom.linkedStylesSummary)
                                    .font(.footnote)
                                    .foregroundStyle(custom.linkedStyles.isEmpty ? AppTheme.warning : AppTheme.textMuted)
                                    .lineLimit(2)
                                    .multilineTextAlignment(.leading)
                            }
                            Spacer(minLength: 8)
                            Text("Edit")
                                .font(.footnote.weight(.medium))
                                .foregroundStyle(AppTheme.textMuted)
                            Image(systemName: "chevron.right")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(AppTheme.textFaint)
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 12)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }

                if custom.linkedStyles.isEmpty {
                    PlainSectionFooter(
                        text: "Link at least one writing style so \(custom.name) terms activate automatically."
                    )
                }
            }

            PlainCard {
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 14))
                        .foregroundStyle(AppTheme.textFaint)

                    TextField(
                        "",
                        text: $searchText,
                        prompt: Text(isSnippetsSelected ? "Search snippets…" : "Search \(activeDictionaryName.lowercased()) terms…")
                            .foregroundStyle(AppTheme.textFaint)
                    )
                    .font(.subheadline)
                    .foregroundStyle(AppTheme.textBase)
                    .accessibilityLabel(isSnippetsSelected ? "Search snippets" : "Search \(activeDictionaryName) terms")

                    if !searchText.isEmpty {
                        Button {
                            searchText = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 14))
                                .foregroundStyle(AppTheme.textFaint)
                                .frame(width: 32, height: 32)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Clear search")
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 11)
            }

            if isSnippetsSelected {
                snippetsListContent
            } else {
                vocabularyListContent
            }
        }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    if isSnippetsSelected {
                        isAddingSnippet = true
                    } else {
                        isAddingWord = true
                    }
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 16, weight: .semibold))
                }
                .accessibilityLabel(isSnippetsSelected ? "Add voice snippet" : "Add word to \(activeDictionaryName)")
            }
        }
        .sheet(isPresented: $isAddingSnippet) {
            SnippetEditorSheet(
                title: "Add Voice Snippet",
                initialTrigger: "",
                initialExpansion: "",
                onSave: { trigger, expansion in
                    viewModel.upsertSnippet(id: nil, trigger: trigger, expansion: expansion)
                },
                onDelete: nil
            )
            .preferredColorScheme(.dark)
            .tint(AppTheme.textBase)
        }
        .sheet(item: $editingSnippet) { snippet in
            SnippetEditorSheet(
                title: "Edit Voice Snippet",
                initialTrigger: snippet.trigger,
                initialExpansion: snippet.expansion,
                onSave: { trigger, expansion in
                    viewModel.upsertSnippet(id: snippet.id, trigger: trigger, expansion: expansion)
                },
                onDelete: {
                    viewModel.deleteSnippet(id: snippet.id)
                }
            )
            .preferredColorScheme(.dark)
            .tint(AppTheme.textBase)
        }
        .sheet(isPresented: $isAddingWord) {
            DictionaryEditorSheet(
                title: "Add to \(activeDictionaryName)",
                termPlaceholder: selectedCustomDictionary == nil
                    ? "e.g. Oso, Katerina, OpenClaw"
                    : "e.g. ARR, QBR, OKR, Asana",
                initialTerm: "",
                initialRule: "",
                onSave: { term, rule in
                    viewModel.upsertVocabularyTerm(
                        in: effectiveSelection,
                        originalTerm: nil,
                        term: term,
                        rule: rule
                    )
                },
                onDelete: nil
            )
            .preferredColorScheme(.dark)
            .tint(AppTheme.textBase)
        }
        .sheet(item: $editingEntry) { item in
            DictionaryEditorSheet(
                title: "Edit Word",
                termPlaceholder: "Target spelling",
                initialTerm: item.term,
                initialRule: item.rule,
                onSave: { term, rule in
                    viewModel.upsertVocabularyTerm(
                        in: effectiveSelection,
                        originalTerm: item.term,
                        term: term,
                        rule: rule
                    )
                },
                onDelete: {
                    viewModel.deleteVocabularyTerm(item.term, in: effectiveSelection)
                }
            )
            .preferredColorScheme(.dark)
            .tint(AppTheme.textBase)
        }
        .sheet(isPresented: $isCreatingDictionary) {
            CustomDictionaryConfigSheet(
                title: "New Dictionary",
                initialName: "",
                initialLinkedStyles: [],
                onSave: { name, styles in
                    let created = viewModel.createCustomDictionary(name: name, linkedStyles: styles)
                    selection = .custom(created.id)
                },
                onDelete: nil
            )
            .preferredColorScheme(.dark)
            .tint(AppTheme.textBase)
        }
        .sheet(item: $editingDictionary) { dictionary in
            CustomDictionaryConfigSheet(
                title: "Dictionary Settings",
                initialName: dictionary.name,
                initialLinkedStyles: dictionary.linkedStyles,
                onSave: { name, styles in
                    viewModel.updateCustomDictionary(id: dictionary.id, name: name, linkedStyles: styles)
                },
                onDelete: {
                    viewModel.deleteCustomDictionary(id: dictionary.id)
                    selection = .general
                }
            )
            .preferredColorScheme(.dark)
            .tint(AppTheme.textBase)
        }
        .confirmationDialog(
            isSnippetsSelected ? "Clear All Voice Snippets?" : "Clear \(activeDictionaryName) Terms?",
            isPresented: $showClearConfirmation,
            titleVisibility: .visible
        ) {
            Button(isSnippetsSelected ? "Clear Snippets" : "Clear Terms", role: .destructive) {
                viewModel.clearVocabulary(in: effectiveSelection)
            }
            Button("Cancel", role: .cancel) {}
        }
    }

    // MARK: - List Content Views

    @ViewBuilder
    private var vocabularyListContent: some View {
        let allEntries = allEntriesInSelection
        let entries = filteredEntries(from: allEntries)
        let destinations = moveDestinations

        if entries.isEmpty {
            PlainCard {
                VStack(alignment: .leading, spacing: 6) {
                    Text(allEntries.isEmpty ? "No terms in \(activeDictionaryName) yet" : "No matching terms")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(AppTheme.textBase)
                    Text(emptyStateSubtitle(hasAnyEntries: !allEntries.isEmpty))
                        .font(.footnote)
                        .foregroundStyle(AppTheme.textMuted)
                }
                .padding(16)
            }
        } else {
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
                        if !destinations.isEmpty {
                            ForEach(destinations, id: \.selection) { dest in
                                Button {
                                    viewModel.moveVocabularyTerm(
                                        entry.term,
                                        rule: entry.rule,
                                        from: effectiveSelection,
                                        to: dest.selection
                                    )
                                } label: {
                                    Label("Move to \(dest.name)", systemImage: "arrow.right.doc.on.clipboard")
                                }
                            }
                        }
                        Button(role: .destructive) {
                            viewModel.deleteVocabularyTerm(entry.term, in: effectiveSelection)
                        } label: {
                            Label("Delete", systemImage: "trash")
                        }
                    }
                }
            }
        }

        if !allEntries.isEmpty {
            Button {
                showClearConfirmation = true
            } label: {
                Text("Clear \(activeDictionaryName) terms")
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(AppTheme.danger)
                    .padding(.horizontal, 16)
                    .padding(.top, 4)
            }
            .buttonStyle(.plain)
        }
    }

    @ViewBuilder
    private var snippetsListContent: some View {
        let allSnippets = viewModel.sortedSnippets
        let snippets = filteredSnippets

        if snippets.isEmpty {
            PlainCard {
                VStack(alignment: .leading, spacing: 6) {
                    Text(allSnippets.isEmpty ? "No voice snippets yet" : "No matching snippets")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(AppTheme.textBase)
                    Text(allSnippets.isEmpty
                        ? "Tap + to expand spoken shortcuts like \"my email\" or \"my calendar link\" into exact text during cleanup."
                        : "Try a different search term or tap + to add a new snippet.")
                        .font(.footnote)
                        .foregroundStyle(AppTheme.textMuted)
                }
                .padding(16)
            }
        } else {
            PlainCard {
                ForEach(snippets) { snippet in
                    if snippet.id != snippets.first?.id {
                        PlainDivider()
                    }
                    Button {
                        editingSnippet = snippet
                    } label: {
                        HStack(spacing: 12) {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(snippet.trigger)
                                    .font(.body.weight(.medium))
                                    .foregroundStyle(AppTheme.textBase)
                                Text(snippet.expansion)
                                    .font(.footnote)
                                    .foregroundStyle(AppTheme.textMuted)
                                    .lineLimit(2)
                                    .multilineTextAlignment(.leading)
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
                            viewModel.deleteSnippet(id: snippet.id)
                        } label: {
                            Label("Delete", systemImage: "trash")
                        }
                    }
                }
            }
        }

        if viewModel.config.provider == .off {
            PlainSectionFooter(
                text: "Voice snippets expand automatically when AI cleanup is enabled in Cleanup settings."
            )
        } else if !viewModel.isAppleCleanupSupported {
            PlainSectionFooter(
                text: "Voice snippets expand automatically when AI cleanup is available on an Apple Intelligence–compatible device."
            )
        }

        if !allSnippets.isEmpty {
            Button {
                showClearConfirmation = true
            } label: {
                Text("Clear snippets")
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(AppTheme.danger)
                    .padding(.horizontal, 16)
                    .padding(.top, 4)
            }
            .buttonStyle(.plain)
        }
    }

    // MARK: - Dictionary Selector Pills

    private var dictionarySelectorBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                dictionaryPill(
                    title: "General",
                    count: viewModel.config.vocabulary.count,
                    isSelected: effectiveSelection == .general
                ) {
                    selection = .general
                }

                ForEach(viewModel.config.customDictionaries) { dictionary in
                    let isSelected = effectiveSelection == .custom(dictionary.id)
                    dictionaryPill(
                        title: dictionary.name,
                        count: dictionary.entries.count,
                        isSelected: isSelected
                    ) {
                        selection = .custom(dictionary.id)
                    }
                }

                dictionaryPill(
                    title: "Snippets",
                    count: viewModel.config.snippets.count,
                    isSelected: isSnippetsSelected
                ) {
                    selection = .snippets
                }

                Button {
                    isCreatingDictionary = true
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "plus")
                            .font(.system(size: 12, weight: .semibold))
                        Text("New")
                            .font(.subheadline.weight(.medium))
                    }
                    .foregroundStyle(AppTheme.textMuted)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(AppTheme.layer01, in: Capsule())
                    .overlay(
                        Capsule()
                            .strokeBorder(AppTheme.borderStrong, lineWidth: 1)
                    )
                }
                .buttonStyle(.plain)
                .accessibilityLabel("New dictionary")
            }
            .padding(.vertical, 2)
        }
        .scrollEdgeEffectHidden(true, for: .all)
    }

    private func dictionaryPill(
        title: String,
        count: Int,
        isSelected: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Text(title)
                    .font(.subheadline.weight(isSelected ? .semibold : .medium))
                    .lineLimit(1)
                if count > 0 {
                    Text("\(count)")
                        .font(.caption.monospacedDigit().weight(.medium))
                        .foregroundStyle(isSelected ? AppTheme.textContrast.opacity(0.75) : AppTheme.textMuted)
                }
            }
            .foregroundStyle(isSelected ? AppTheme.textContrast : AppTheme.textBase)
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(isSelected ? AppTheme.bgContrast : AppTheme.layer01, in: Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private func emptyStateSubtitle(hasAnyEntries: Bool) -> String {
        if hasAnyEntries {
            return "Try a different search term or tap + to add a new word."
        }
        if let custom = selectedCustomDictionary {
            return "Tap + to add acronyms, project names, or jargon specific to \(custom.name)."
        }
        return "Tap + to add names, abbreviations, or phonetic hints."
    }
}

private struct DictionaryEntryItem: Identifiable {
    let term: String
    let rule: String
    var id: String { term }
}

private struct DictionaryEditorSheet: View {
    let title: String
    let termPlaceholder: String
    let onSave: (String, String) -> Void
    let onDelete: (() -> Void)?

    @Environment(\.dismiss) private var dismiss
    @State private var term: String
    @State private var rule: String

    init(
        title: String,
        termPlaceholder: String,
        initialTerm: String,
        initialRule: String,
        onSave: @escaping (String, String) -> Void,
        onDelete: (() -> Void)?
    ) {
        self.title = title
        self.termPlaceholder = termPlaceholder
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
                        prompt: Text(termPlaceholder).foregroundStyle(AppTheme.textFaint)
                    )
                    .font(.body)
                    .foregroundStyle(AppTheme.textBase)
                    .autocorrectionDisabled()
                    .padding(16)
                    .accessibilityLabel("Target spelling")
                }

                PlainSectionHeader(title: "Context / Rule")
                PlainCard {
                    TextField(
                        "",
                        text: $rule,
                        prompt: Text("e.g. My dog's name (sounds like 'also') — optional").foregroundStyle(AppTheme.textFaint),
                        axis: .vertical
                    )
                    .font(.subheadline)
                    .foregroundStyle(AppTheme.textBase)
                    .lineLimit(3...6)
                    .padding(16)
                    .accessibilityLabel("Context or rule")
                }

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

private struct CustomDictionaryConfigSheet: View {
    let title: String
    let onSave: (String, [DictationStyle]) -> Void
    let onDelete: (() -> Void)?

    @Environment(\.dismiss) private var dismiss
    @State private var name: String
    @State private var selectedStyles: Set<DictationStyle>
    @State private var showDeleteConfirmation = false

    init(
        title: String,
        initialName: String,
        initialLinkedStyles: [DictationStyle],
        onSave: @escaping (String, [DictationStyle]) -> Void,
        onDelete: (() -> Void)?
    ) {
        self.title = title
        self.onSave = onSave
        self.onDelete = onDelete
        _name = State(initialValue: initialName)
        _selectedStyles = State(initialValue: Set(initialLinkedStyles))
    }

    private var canSave: Bool {
        !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        NavigationStack {
            PlainPageScaffold(title: title) {
                PlainSectionHeader(title: "Dictionary Name")
                PlainCard {
                    TextField(
                        "",
                        text: $name,
                        prompt: Text("e.g. Work, Medical, Clients").foregroundStyle(AppTheme.textFaint)
                    )
                    .font(.body)
                    .foregroundStyle(AppTheme.textBase)
                    .padding(16)
                    .accessibilityLabel("Dictionary name")
                }

                PlainSectionHeader(title: "Linked Writing Styles")
                PlainCard {
                    ForEach(DictationStyle.allCases) { style in
                        if style != DictationStyle.allCases.first {
                            PlainDivider()
                        }
                        let isLinked = selectedStyles.contains(style)
                        Button {
                            if isLinked {
                                selectedStyles.remove(style)
                            } else {
                                selectedStyles.insert(style)
                            }
                        } label: {
                            HStack(spacing: 12) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(style.displayName)
                                        .font(.body)
                                        .foregroundStyle(AppTheme.textBase)
                                    Text(style.subtitle)
                                        .font(.footnote)
                                        .foregroundStyle(AppTheme.textMuted)
                                }
                                Spacer(minLength: 8)
                                Image(systemName: isLinked ? "checkmark.circle.fill" : "circle")
                                    .font(.system(size: 19, weight: .medium))
                                    .foregroundStyle(isLinked ? AppTheme.success : AppTheme.textFaint)
                            }
                            .padding(.horizontal, 16)
                            .padding(.vertical, 12)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(isLinked ? .isSelected : [])
                    }
                }

                if onDelete != nil {
                    Button {
                        showDeleteConfirmation = true
                    } label: {
                        Text("Delete Dictionary")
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
                        let ordered = CustomDictionary.normalizedStyles(Array(selectedStyles))
                        onSave(name, ordered)
                        dismiss()
                    }
                    .fontWeight(.semibold)
                    .disabled(!canSave)
                }
            }
            .confirmationDialog(
                "Delete Dictionary?",
                isPresented: $showDeleteConfirmation,
                titleVisibility: .visible
            ) {
                Button("Delete Dictionary", role: .destructive) {
                    onDelete?()
                    dismiss()
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
                Text("This permanently deletes all terms inside \(trimmedName.isEmpty ? "this dictionary" : trimmedName).")
            }
        }
    }
}

private struct SnippetEditorSheet: View {
    let title: String
    let onSave: (String, String) -> Void
    let onDelete: (() -> Void)?

    @Environment(\.dismiss) private var dismiss
    @State private var trigger: String
    @State private var expansion: String

    init(
        title: String,
        initialTrigger: String,
        initialExpansion: String,
        onSave: @escaping (String, String) -> Void,
        onDelete: (() -> Void)?
    ) {
        self.title = title
        self.onSave = onSave
        self.onDelete = onDelete
        _trigger = State(initialValue: initialTrigger)
        _expansion = State(initialValue: initialExpansion)
    }

    private var canSave: Bool {
        !trigger.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !expansion.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        NavigationStack {
            PlainPageScaffold(title: title) {
                PlainSectionHeader(title: "Spoken Trigger")
                PlainCard {
                    TextField(
                        "",
                        text: $trigger,
                        prompt: Text("e.g. my email, my calendar link").foregroundStyle(AppTheme.textFaint)
                    )
                    .font(.body)
                    .foregroundStyle(AppTheme.textBase)
                    .padding(16)
                    .accessibilityLabel("Spoken trigger")
                }

                PlainSectionHeader(title: "Exact Replacement")
                PlainCard {
                    TextField(
                        "",
                        text: $expansion,
                        prompt: Text("e.g. name@domain.com or https://cal.com/you").foregroundStyle(AppTheme.textFaint),
                        axis: .vertical
                    )
                    .font(.subheadline)
                    .foregroundStyle(AppTheme.textBase)
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                    .lineLimit(2...6)
                    .padding(16)
                    .accessibilityLabel("Exact replacement")
                }

                if let onDelete {
                    Button {
                        onDelete()
                        dismiss()
                    } label: {
                        Text("Delete Snippet")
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
                        onSave(trigger, expansion)
                        dismiss()
                    }
                    .fontWeight(.semibold)
                    .disabled(!canSave)
                }
            }
        }
    }
}

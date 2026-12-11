import ClearDictationKit
import SwiftUI
import UniformTypeIdentifiers

extension UTType {
    static let clearDictTemplate = UTType(exportedAs: ClearDictTemplate.utTypeIdentifier)
}

struct ShareableClearDictTemplate: Transferable {
    let template: ClearDictTemplate

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(exportedContentType: .clearDictTemplate) { item in
            let data = try item.template.encodeJSON()
            let dir = FileManager.default.temporaryDirectory
                .appendingPathComponent("ClearDictationShare", isDirectory: true)
                .appendingPathComponent(UUID().uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let url = dir.appendingPathComponent(item.template.suggestedFileName)
            try data.write(to: url, options: .atomic)
            return SentTransferredFile(url)
        }
        .suggestedFileName { $0.template.suggestedFileName }
    }
}

struct DictionaryView: View {
    private enum ActiveSheet: Identifiable {
        case addWord
        case editWord(DictionaryEntryItem)
        case addSnippet
        case editSnippet(DictationSnippet)
        case createDictionary
        case editDictionary(CustomDictionary)

        var id: String {
            switch self {
            case .addWord: "addWord"
            case .editWord(let item): "editWord-\(item.id)"
            case .addSnippet: "addSnippet"
            case .editSnippet(let snippet): "editSnippet-\(snippet.id.uuidString)"
            case .createDictionary: "createDictionary"
            case .editDictionary(let dict): "editDictionary-\(dict.id.uuidString)"
            }
        }
    }

    @Bindable var viewModel: AppViewModel

    @State private var searchText = ""
    @State private var activeSheet: ActiveSheet?
    @State private var isImportingTemplate = false
    @State private var showClearConfirmation = false

    private var selection: DictionarySelection {
        get { viewModel.selectedDictionarySelection }
        nonmutating set { viewModel.selectedDictionarySelection = newValue }
    }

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
                        activeSheet = .editDictionary(custom)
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
            ToolbarItemGroup(placement: .topBarTrailing) {
                Menu {
                    if let exportTemplate = viewModel.makeTemplate(for: effectiveSelection) {
                        ShareLink(
                            item: ShareableClearDictTemplate(template: exportTemplate),
                            preview: SharePreview(
                                exportTemplate.suggestedFileName,
                                image: Image(systemName: exportTemplate.kind == .snippets ? "bolt.horizontal" : "text.book.closed")
                            )
                        ) {
                            Label("Share \(activeDictionaryName)…", systemImage: "square.and.arrow.up")
                        }
                    }

                    Button {
                        isImportingTemplate = true
                    } label: {
                        Label("Import Template…", systemImage: "square.and.arrow.down")
                    }

                    if let custom = selectedCustomDictionary {
                        Divider()
                        Button {
                            activeSheet = .editDictionary(custom)
                        } label: {
                            Label("Edit \(custom.name)…", systemImage: "slider.horizontal.3")
                        }
                    }
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.system(size: 16, weight: .semibold))
                }
                .accessibilityLabel("Share or import templates")

                Button {
                    if isSnippetsSelected {
                        activeSheet = .addSnippet
                    } else {
                        activeSheet = .addWord
                    }
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 16, weight: .semibold))
                }
                .accessibilityLabel(isSnippetsSelected ? "Add voice snippet" : "Add word to \(activeDictionaryName)")
            }
        }
        .onAppear {
            viewModel.refreshLiveState()
        }
        .onChange(of: viewModel.selectedDictionarySelection) { _, _ in
            searchText = ""
        }
        .fileImporter(
            isPresented: $isImportingTemplate,
            allowedContentTypes: [.clearDictTemplate, .json]
        ) { result in
            switch result {
            case .success(let url):
                // Yield briefly so UIDocumentPickerViewController finishes dismissing before presenting TemplateImportSheet.
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(150))
                    viewModel.importTemplate(fromFileURL: url, cleanInboxCopy: false)
                }
            case .failure(let error):
                viewModel.showToast(error.localizedDescription, isError: true)
            }
        }
        .sheet(item: $activeSheet) { sheet in
            Group {
                switch sheet {
                case .addSnippet:
                    SnippetEditorSheet(
                        title: "Add Voice Snippet",
                        initialTrigger: "",
                        initialExpansion: "",
                        onSave: { trigger, expansion in
                            viewModel.upsertSnippet(id: nil, trigger: trigger, expansion: expansion)
                        },
                        onDelete: nil
                    )

                case .editSnippet(let snippet):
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

                case .addWord:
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

                case .editWord(let item):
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

                case .createDictionary:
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

                case .editDictionary(let dictionary):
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
                }
            }
            .preferredColorScheme(.dark)
            .tint(AppTheme.textBase)
        }
        .alert(
            isSnippetsSelected ? "Clear All Voice Snippets?" : "Clear \(activeDictionaryName) Terms?",
            isPresented: $showClearConfirmation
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
                VStack(alignment: .leading, spacing: 10) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(allEntries.isEmpty ? "No terms in \(activeDictionaryName) yet" : "No matching terms")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(AppTheme.textBase)
                        Text(emptyStateSubtitle(hasAnyEntries: !allEntries.isEmpty))
                            .font(.footnote)
                            .foregroundStyle(AppTheme.textMuted)
                    }

                    if allEntries.isEmpty {
                        Button {
                            isImportingTemplate = true
                        } label: {
                            Label("Import Template", systemImage: "square.and.arrow.down")
                                .font(.footnote.weight(.medium))
                                .foregroundStyle(AppTheme.textBase)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 7)
                                .background(AppTheme.layer02, in: Capsule())
                        }
                        .buttonStyle(.plain)
                    }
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
                        activeSheet = .editWord(DictionaryEntryItem(term: entry.term, rule: entry.rule))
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
                VStack(alignment: .leading, spacing: 10) {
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

                    if allSnippets.isEmpty {
                        Button {
                            isImportingTemplate = true
                        } label: {
                            Label("Import Template", systemImage: "square.and.arrow.down")
                                .font(.footnote.weight(.medium))
                                .foregroundStyle(AppTheme.textBase)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 7)
                                .background(AppTheme.layer02, in: Capsule())
                        }
                        .buttonStyle(.plain)
                    }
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
                        activeSheet = .editSnippet(snippet)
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
                text: "Voice snippets expand automatically when AI cleanup is enabled in Settings."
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
                    activeSheet = .createDictionary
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
                            .padding(.vertical, 12)
                            .frame(maxWidth: .infinity, minHeight: 44)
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
                            .padding(.vertical, 12)
                            .frame(maxWidth: .infinity, minHeight: 44)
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
            .alert(
                "Delete Dictionary?",
                isPresented: $showDeleteConfirmation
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
                            .padding(.vertical, 12)
                            .frame(maxWidth: .infinity, minHeight: 44)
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

// MARK: - Template Import Preview Sheet

struct TemplateImportSheet: View {
    private enum DictionaryImportMode: String, CaseIterable, Identifiable {
        case addAsNew = "New Dictionary"
        case merge = "Merge Existing"

        var id: String { rawValue }
    }

    @Bindable var viewModel: AppViewModel
    let template: ClearDictTemplate

    @Environment(\.dismiss) private var dismiss
    @State private var importMode: DictionaryImportMode = .addAsNew
    @State private var newDictionaryName: String
    @State private var selectedStyles: Set<DictationStyle>
    @State private var mergeDestination: DictionarySelection
    @State private var overwriteExisting = false

    init(viewModel: AppViewModel, template: ClearDictTemplate) {
        self.viewModel = viewModel
        self.template = template
        let isGeneralExport = template.name.caseInsensitiveCompare("General") == .orderedSame
            && template.linkedStyles.isEmpty
        _importMode = State(initialValue: isGeneralExport ? .merge : .addAsNew)
        _newDictionaryName = State(initialValue: template.name)
        _selectedStyles = State(initialValue: Set(template.linkedStyles))
        if isGeneralExport {
            _mergeDestination = State(initialValue: .general)
        } else if let matching = viewModel.config.customDictionaries.first(where: {
            $0.name.localizedCaseInsensitiveCompare(template.name) == .orderedSame
        }) {
            _mergeDestination = State(initialValue: .custom(matching.id))
        } else {
            _mergeDestination = State(initialValue: .general)
        }
    }

    private var destinationEntries: [String: String] {
        switch mergeDestination {
        case .general:
            return viewModel.config.vocabulary
        case .custom(let id):
            return viewModel.customDictionary(for: id)?.entries ?? [:]
        case .snippets:
            return [:]
        }
    }

    private var dictionaryMergeSummary: ClearDictTemplate.MergeSummary {
        template.vocabularyMergeSummary(
            into: destinationEntries,
            overwriteExisting: overwriteExisting
        )
    }

    private var dictionaryConflictCount: Int {
        template.vocabularyConflictCount(against: destinationEntries)
    }

    private var snippetsMergeSummary: ClearDictTemplate.MergeSummary {
        template.snippetsMergeSummary(
            into: viewModel.config.snippets,
            overwriteExisting: overwriteExisting
        )
    }

    private var snippetsConflictCount: Int {
        template.snippetsConflictCount(against: viewModel.config.snippets)
    }

    private var canImport: Bool {
        switch template.kind {
        case .dictionary:
            switch importMode {
            case .addAsNew:
                return !newDictionaryName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            case .merge:
                return dictionaryMergeSummary.totalChanges > 0
            }
        case .snippets:
            return snippetsMergeSummary.totalChanges > 0
        }
    }

    var body: some View {
        NavigationStack {
            PlainPageScaffold(
                title: template.kind == .snippets ? "Import Snippets" : "Import Dictionary"
            ) {
                headerSummaryCard

                if template.kind == .dictionary {
                    dictionaryImportOptions
                } else {
                    snippetsImportOptions
                }

                previewSection
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Import") {
                        performImport()
                        dismiss()
                    }
                    .fontWeight(.semibold)
                    .disabled(!canImport)
                }
            }
        }
    }

    private var headerSummaryCard: some View {
        PlainCard {
            HStack(spacing: 12) {
                Image(systemName: template.kind == .snippets ? "bolt.horizontal" : "text.book.closed")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(AppTheme.textBase)
                    .frame(width: 34, height: 34)
                    .background(AppTheme.layer02, in: RoundedRectangle(cornerRadius: 9, style: .continuous))

                VStack(alignment: .leading, spacing: 3) {
                    Text(template.name)
                        .font(.body.weight(.semibold))
                        .foregroundStyle(AppTheme.textBase)
                    Text(headerSubtitle)
                        .font(.footnote)
                        .foregroundStyle(AppTheme.textMuted)
                }

                Spacer(minLength: 8)
            }
            .padding(16)
        }
    }

    private var headerSubtitle: String {
        let count = template.itemCount
        switch template.kind {
        case .dictionary:
            let noun = count == 1 ? "term" : "terms"
            if template.linkedStyles.isEmpty {
                return "\(count) \(noun)"
            }
            let styles = template.linkedStyles.map(\.displayName).joined(separator: ", ")
            return "\(count) \(noun) · \(styles)"
        case .snippets:
            let noun = count == 1 ? "voice snippet" : "voice snippets"
            return "\(count) \(noun)"
        }
    }

    @ViewBuilder
    private var dictionaryImportOptions: some View {
        PlainCard {
            HStack(spacing: 6) {
                ForEach(DictionaryImportMode.allCases) { mode in
                    let active = importMode == mode
                    Button {
                        importMode = mode
                    } label: {
                        Text(mode.rawValue)
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(active ? AppTheme.textContrast : AppTheme.textMuted)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 9)
                            .background(
                                active ? AppTheme.bgContrast : Color.clear,
                                in: RoundedRectangle(cornerRadius: 9, style: .continuous)
                            )
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(4)
        }

        if importMode == .addAsNew {
            PlainSectionHeader(title: "Dictionary Name")
            PlainCard {
                TextField(
                    "",
                    text: $newDictionaryName,
                    prompt: Text("e.g. Work, Medical, Legal").foregroundStyle(AppTheme.textFaint)
                )
                .font(.body)
                .foregroundStyle(AppTheme.textBase)
                .padding(16)
                .accessibilityLabel("Imported dictionary name")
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
                            Text(style.displayName)
                                .font(.body)
                                .foregroundStyle(AppTheme.textBase)
                            Spacer(minLength: 8)
                            Image(systemName: isLinked ? "checkmark.circle.fill" : "circle")
                                .font(.system(size: 18, weight: .medium))
                                .foregroundStyle(isLinked ? AppTheme.success : AppTheme.textFaint)
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 11)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(isLinked ? .isSelected : [])
                }
            }
        } else {
            PlainSectionHeader(title: "Merge Into")
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    mergeDestinationPill(title: "General", target: .general)
                    ForEach(viewModel.config.customDictionaries) { dict in
                        mergeDestinationPill(title: dict.name, target: .custom(dict.id))
                    }
                }
                .padding(.vertical, 2)
            }
            .scrollEdgeEffectHidden(true, for: .all)

            mergeStatusCard(
                summary: dictionaryMergeSummary,
                conflictCount: dictionaryConflictCount,
                noun: "term"
            )
        }
    }

    @ViewBuilder
    private var snippetsImportOptions: some View {
        mergeStatusCard(
            summary: snippetsMergeSummary,
            conflictCount: snippetsConflictCount,
            noun: "snippet"
        )
    }

    private func mergeDestinationPill(title: String, target: DictionarySelection) -> some View {
        let active = mergeDestination == target
        return Button {
            mergeDestination = target
        } label: {
            Text(title)
                .font(.subheadline.weight(.medium))
                .lineLimit(1)
                .foregroundStyle(active ? AppTheme.textContrast : AppTheme.textMuted)
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(active ? AppTheme.bgContrast : AppTheme.layer01, in: Capsule())
        }
        .buttonStyle(.plain)
    }

    private func mergeStatusCard(
        summary: ClearDictTemplate.MergeSummary,
        conflictCount: Int,
        noun: String
    ) -> some View {
        PlainCard {
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 8) {
                    PlainStatusDot(
                        color: summary.totalChanges > 0 ? AppTheme.success : AppTheme.textFaint,
                        size: 7
                    )
                    Text(mergeSummaryText(summary: summary, noun: noun))
                        .font(.subheadline)
                        .foregroundStyle(AppTheme.textBase)
                    Spacer(minLength: 8)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)

                if conflictCount > 0 {
                    PlainDivider()
                    Toggle(
                        "Update \(conflictCount) existing \(conflictCount == 1 ? noun : "\(noun)s")",
                        isOn: $overwriteExisting
                    )
                    .foregroundStyle(AppTheme.textBase)
                    .tint(AppTheme.success)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)
                }
            }
        }
    }

    private func mergeSummaryText(summary: ClearDictTemplate.MergeSummary, noun: String) -> String {
        var parts: [String] = []
        if summary.addedCount > 0 {
            parts.append("+\(summary.addedCount) new \(summary.addedCount == 1 ? noun : "\(noun)s")")
        }
        if summary.updatedCount > 0 {
            parts.append("\(summary.updatedCount) updated")
        }
        if summary.unchangedCount > 0 {
            parts.append("\(summary.unchangedCount) unchanged")
        }
        if parts.isEmpty {
            return "Nothing new to import"
        }
        return parts.joined(separator: " · ")
    }

    @ViewBuilder
    private var previewSection: some View {
        let entries = template.sortedEntries
        let snippets = template.sortedSnippets

        PlainSectionHeader(title: template.kind == .snippets ? "Snippets Preview" : "Terms Preview")

        PlainCard {
            if template.kind == .dictionary {
                ForEach(Array(entries.enumerated()), id: \.element.term) { index, item in
                    if index > 0 {
                        PlainDivider()
                    }
                    VStack(alignment: .leading, spacing: 3) {
                        Text(item.term)
                            .font(.body.weight(.medium))
                            .foregroundStyle(AppTheme.textBase)
                        if !item.rule.isEmpty {
                            Text(item.rule)
                                .font(.footnote)
                                .foregroundStyle(AppTheme.textMuted)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 11)
                }
            } else {
                ForEach(Array(snippets.enumerated()), id: \.element.id) { index, item in
                    if index > 0 {
                        PlainDivider()
                    }
                    VStack(alignment: .leading, spacing: 3) {
                        Text(item.trigger)
                            .font(.body.weight(.medium))
                            .foregroundStyle(AppTheme.textBase)
                        Text(item.expansion)
                            .font(.footnote)
                            .foregroundStyle(AppTheme.textMuted)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 11)
                }
            }
        }
    }

    private func performImport() {
        switch template.kind {
        case .dictionary:
            switch importMode {
            case .addAsNew:
                viewModel.importDictionaryAsNew(
                    from: template,
                    name: newDictionaryName,
                    linkedStyles: Array(selectedStyles)
                )
            case .merge:
                viewModel.mergeDictionary(
                    from: template,
                    into: mergeDestination,
                    overwriteExisting: overwriteExisting
                )
            }
        case .snippets:
            viewModel.mergeSnippets(
                from: template,
                overwriteExisting: overwriteExisting
            )
        }
    }
}

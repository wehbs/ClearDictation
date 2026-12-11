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

        var supportsMediumDetent: Bool {
            switch self {
            case .addWord, .editWord, .addSnippet, .editSnippet:
                true
            case .createDictionary, .editDictionary:
                false
            }
        }
    }

    @Bindable var viewModel: AppViewModel
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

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
        List {
            Section {
                dictionarySelectorBar
                    .listRowBackground(Color.clear)
                    .listRowInsets(EdgeInsets(top: 0, leading: 0, bottom: 0, trailing: 0))
                    .listRowSeparator(.hidden)
            }

            if let custom = selectedCustomDictionary {
                Section {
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
                                    .lineLimit(dynamicTypeSize.isAccessibilitySize ? 4 : 2)
                                    .multilineTextAlignment(.leading)
                            }
                            Spacer(minLength: 8)
                            Text("Edit")
                                .font(.footnote.weight(.medium))
                                .foregroundStyle(AppTheme.textMuted)
                            Image(systemName: "chevron.right")
                                .font(.footnote.weight(.semibold))
                                .foregroundStyle(AppTheme.textFaint)
                                .accessibilityHidden(true)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(PlainRowButtonStyle())
                } footer: {
                    if custom.linkedStyles.isEmpty {
                        Text("Link at least one writing style so \(custom.name) terms activate automatically.")
                            .font(.footnote)
                            .foregroundStyle(AppTheme.textFaint)
                    }
                }
                .listRowBackground(AppTheme.bgBase)
            }

            if isSnippetsSelected {
                snippetsListSections
            } else {
                vocabularyListSections
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .scrollDismissesKeyboard(.interactively)
        .background(AppTheme.bgDeep.ignoresSafeArea())
        .navigationTitle("Dictionary")
        .navigationBarTitleDisplayMode(.inline)
        .searchable(
            text: $searchText,
            prompt: isSnippetsSelected ? "Search snippets" : "Search \(activeDictionaryName) terms"
        )
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                // Primary Add action placed first so it sits at the top of iPhone Duo's vertical rail.
                Button {
                    if isSnippetsSelected {
                        activeSheet = .addSnippet
                    } else {
                        activeSheet = .addWord
                    }
                } label: {
                    Label(
                        isSnippetsSelected ? "Add Snippet" : "Add Term",
                        systemImage: "plus"
                    )
                }

                // Distinct Share & Import icon (reserving bare ellipsis for system overflow on iPhone Duo).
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
                    Label("Share & Import", systemImage: "square.and.arrow.up")
                }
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
            .tint(AppTheme.textBase)
            .presentationDetents(sheet.supportsMediumDetent ? [.medium, .large] : [.large])
            .presentationDragIndicator(sheet.supportsMediumDetent ? .visible : .automatic)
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

    // MARK: - List Content Sections

    @ViewBuilder
    private var vocabularyListSections: some View {
        let allEntries = allEntriesInSelection
        let entries = filteredEntries(from: allEntries)
        let destinations = moveDestinations

        Section {
            if entries.isEmpty {
                emptyStateRow(
                    title: allEntries.isEmpty ? "No Terms in \(activeDictionaryName) Yet" : "No Matching Terms",
                    subtitle: emptyStateSubtitle(hasAnyEntries: !allEntries.isEmpty),
                    primaryTitle: "Add Term",
                    showActions: allEntries.isEmpty
                ) {
                    activeSheet = .addWord
                }
            } else {
                ForEach(entries) { entry in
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
                                        .lineLimit(dynamicTypeSize.isAccessibilitySize ? 4 : 2)
                                        .multilineTextAlignment(.leading)
                                }
                            }
                            Spacer(minLength: 8)
                            Image(systemName: "chevron.right")
                                .font(.footnote.weight(.semibold))
                                .foregroundStyle(AppTheme.textFaint)
                                .accessibilityHidden(true)
                        }
                        .padding(.vertical, 4)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(PlainRowButtonStyle())
                    .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                        Button(role: .destructive) {
                            viewModel.deleteVocabularyTerm(entry.term, in: effectiveSelection)
                        } label: {
                            Label("Delete", systemImage: "trash")
                        }
                    }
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
        .listRowBackground(AppTheme.bgBase)
        .listRowSeparatorTint(AppTheme.borderWeak)

        if !allEntries.isEmpty {
            Section {
                Button(role: .destructive) {
                    showClearConfirmation = true
                } label: {
                    Text("Clear \(activeDictionaryName) Terms")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(AppTheme.danger)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .listRowBackground(AppTheme.bgBase)
        }
    }

    @ViewBuilder
    private var snippetsListSections: some View {
        let allSnippets = viewModel.sortedSnippets
        let snippets = filteredSnippets

        Section {
            if snippets.isEmpty {
                emptyStateRow(
                    title: allSnippets.isEmpty ? "No Voice Snippets Yet" : "No Matching Snippets",
                    subtitle: allSnippets.isEmpty
                        ? "Expand spoken shortcuts like \"my email\" or \"my calendar link\" into exact text during cleanup."
                        : "Try a different search term or add a new voice snippet.",
                    primaryTitle: "Add Snippet",
                    showActions: allSnippets.isEmpty
                ) {
                    activeSheet = .addSnippet
                }
            } else {
                ForEach(snippets) { snippet in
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
                                    .lineLimit(dynamicTypeSize.isAccessibilitySize ? 4 : 2)
                                    .multilineTextAlignment(.leading)
                            }
                            Spacer(minLength: 8)
                            Image(systemName: "chevron.right")
                                .font(.footnote.weight(.semibold))
                                .foregroundStyle(AppTheme.textFaint)
                                .accessibilityHidden(true)
                        }
                        .padding(.vertical, 4)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(PlainRowButtonStyle())
                    .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                        Button(role: .destructive) {
                            viewModel.deleteSnippet(id: snippet.id)
                        } label: {
                            Label("Delete", systemImage: "trash")
                        }
                    }
                    .contextMenu {
                        Button(role: .destructive) {
                            viewModel.deleteSnippet(id: snippet.id)
                        } label: {
                            Label("Delete", systemImage: "trash")
                        }
                    }
                }
            }
        } footer: {
            if viewModel.config.provider == .off {
                Text("Voice snippets expand automatically when AI cleanup is enabled in Settings.")
                    .font(.footnote)
                    .foregroundStyle(AppTheme.textFaint)
            } else if !viewModel.isAppleCleanupSupported {
                Text("Voice snippets expand automatically when AI cleanup is available on an Apple Intelligence–compatible iPhone.")
                    .font(.footnote)
                    .foregroundStyle(AppTheme.textFaint)
            }
        }
        .listRowBackground(AppTheme.bgBase)
        .listRowSeparatorTint(AppTheme.borderWeak)

        if !allSnippets.isEmpty {
            Section {
                Button(role: .destructive) {
                    showClearConfirmation = true
                } label: {
                    Text("Clear Snippets")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(AppTheme.danger)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .listRowBackground(AppTheme.bgBase)
        }
    }

    @ViewBuilder
    private func emptyStateRow(
        title: String,
        subtitle: String,
        primaryTitle: String,
        showActions: Bool,
        onPrimaryAction: @escaping () -> Void
    ) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 5) {
                Text(title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(AppTheme.textBase)
                Text(subtitle)
                    .font(.footnote)
                    .foregroundStyle(AppTheme.textMuted)
            }

            if showActions {
                let actions = Group {
                    Button(action: onPrimaryAction) {
                        Label(primaryTitle, systemImage: "plus")
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(AppTheme.textContrast)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 8)
                            .background(AppTheme.bgContrast, in: Capsule())
                            .frame(minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(PlainActionButtonStyle())

                    Button {
                        isImportingTemplate = true
                    } label: {
                        Label("Import Template", systemImage: "square.and.arrow.down")
                            .font(.footnote.weight(.medium))
                            .foregroundStyle(AppTheme.textBase)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 8)
                            .background(AppTheme.layer02, in: Capsule())
                            .frame(minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(PlainActionButtonStyle())
                }

                if dynamicTypeSize.isAccessibilitySize {
                    VStack(alignment: .leading, spacing: 8) { actions }
                } else {
                    HStack(spacing: 10) { actions }
                }
            }
        }
        .padding(.vertical, 6)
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
                            .font(.footnote.weight(.semibold))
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
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(PlainActionButtonStyle())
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
                        .foregroundStyle(isSelected ? AppTheme.textContrast.opacity(0.78) : AppTheme.textMuted)
                }
            }
            .foregroundStyle(isSelected ? AppTheme.textContrast : AppTheme.textBase)
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(isSelected ? AppTheme.bgContrast : AppTheme.layer01, in: Capsule())
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(PlainActionButtonStyle())
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private func emptyStateSubtitle(hasAnyEntries: Bool) -> String {
        if hasAnyEntries {
            return "Try a different search term or add a new word."
        }
        if let custom = selectedCustomDictionary {
            return "Add acronyms, project names, or terms specific to \(custom.name)."
        }
        return "Add names, abbreviations, or phonetic hints to keep spellings consistent."
    }
}

private struct DictionaryEntryItem: Identifiable {
    let term: String
    let rule: String
    var id: String { term }
}

private struct DictionaryEditorSheet: View {
    private enum Field {
        case term, rule
    }

    let title: String
    let termPlaceholder: String
    let onSave: (String, String) -> Void
    let onDelete: (() -> Void)?

    @Environment(\.dismiss) private var dismiss
    @FocusState private var focusedField: Field?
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
                    .submitLabel(.next)
                    .focused($focusedField, equals: .term)
                    .onSubmit { focusedField = .rule }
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
                    .focused($focusedField, equals: .rule)
                    .padding(16)
                    .accessibilityLabel("Context or rule")
                }

                if let onDelete {
                    Button(role: .destructive) {
                        onDelete()
                        dismiss()
                    } label: {
                        Text("Delete Word")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(AppTheme.danger)
                            .padding(.vertical, 12)
                            .frame(maxWidth: .infinity, minHeight: 46)
                            .background(AppTheme.dangerSurface, in: RoundedRectangle(cornerRadius: AppTheme.controlRadius, style: .continuous))
                    }
                    .buttonStyle(PlainActionButtonStyle())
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
                    .submitLabel(.done)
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
                                    .font(.title3.weight(.medium))
                                    .foregroundStyle(isLinked ? AppTheme.textBase : AppTheme.textFaint)
                                    .accessibilityHidden(true)
                            }
                            .padding(.horizontal, 16)
                            .padding(.vertical, 12)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(PlainRowButtonStyle())
                        .accessibilityAddTraits(isLinked ? .isSelected : [])
                    }
                }

                if onDelete != nil {
                    Button(role: .destructive) {
                        showDeleteConfirmation = true
                    } label: {
                        Text("Delete Dictionary")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(AppTheme.danger)
                            .padding(.vertical, 12)
                            .frame(maxWidth: .infinity, minHeight: 46)
                            .background(AppTheme.dangerSurface, in: RoundedRectangle(cornerRadius: AppTheme.controlRadius, style: .continuous))
                    }
                    .buttonStyle(PlainActionButtonStyle())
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
    private enum Field {
        case trigger, expansion
    }

    let title: String
    let onSave: (String, String) -> Void
    let onDelete: (() -> Void)?

    @Environment(\.dismiss) private var dismiss
    @FocusState private var focusedField: Field?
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
                    .submitLabel(.next)
                    .focused($focusedField, equals: .trigger)
                    .onSubmit { focusedField = .expansion }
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
                    .focused($focusedField, equals: .expansion)
                    .padding(16)
                    .accessibilityLabel("Exact replacement")
                }

                if let onDelete {
                    Button(role: .destructive) {
                        onDelete()
                        dismiss()
                    } label: {
                        Text("Delete Snippet")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(AppTheme.danger)
                            .padding(.vertical, 12)
                            .frame(maxWidth: .infinity, minHeight: 46)
                            .background(AppTheme.dangerSurface, in: RoundedRectangle(cornerRadius: AppTheme.controlRadius, style: .continuous))
                    }
                    .buttonStyle(PlainActionButtonStyle())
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
    @ScaledMetric(relativeTo: .body) private var iconTileSize: CGFloat = 36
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
                    .font(.body.weight(.semibold))
                    .foregroundStyle(AppTheme.textBase)
                    .frame(width: iconTileSize, height: iconTileSize)
                    .background(AppTheme.layer02, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .accessibilityHidden(true)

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
        Picker("Import Mode", selection: $importMode) {
            ForEach(DictionaryImportMode.allCases) { mode in
                Text(mode.rawValue).tag(mode)
            }
        }
        .pickerStyle(.segmented)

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
                .submitLabel(.done)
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
                                .font(.title3.weight(.medium))
                                .foregroundStyle(isLinked ? AppTheme.textBase : AppTheme.textFaint)
                                .accessibilityHidden(true)
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 12)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(PlainRowButtonStyle())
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
                .font(.subheadline.weight(active ? .semibold : .medium))
                .lineLimit(1)
                .foregroundStyle(active ? AppTheme.textContrast : AppTheme.textBase)
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(active ? AppTheme.bgContrast : AppTheme.layer01, in: Capsule())
                .frame(minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(PlainActionButtonStyle())
        .accessibilityAddTraits(active ? .isSelected : [])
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

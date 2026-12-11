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
        case createDictionary
        case editDictionary(CustomDictionary)

        var id: String {
            switch self {
            case .addWord: "addWord"
            case .editWord(let item): "editWord-\(item.id)"
            case .createDictionary: "createDictionary"
            case .editDictionary(let dict): "editDictionary-\(dict.id.uuidString)"
            }
        }

        var supportsMediumDetent: Bool {
            switch self {
            case .addWord, .editWord:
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
        selectedCustomDictionary?.name ?? "General"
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

            vocabularyListSections
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .scrollDismissesKeyboard(.interactively)
        .background(AppTheme.bgDeep.ignoresSafeArea())
        .navigationTitle("Dictionary")
        .navigationBarTitleDisplayMode(.inline)
        .searchable(
            text: $searchText,
            prompt: "Search \(activeDictionaryName) terms"
        )
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                // Primary Add action placed first so it sits at the top of iPhone Duo's vertical rail.
                Button {
                    activeSheet = .addWord
                } label: {
                    Label("Add Term", systemImage: "plus")
                }

                // Distinct Share & Import icon (reserving bare ellipsis for system overflow on iPhone Duo).
                Menu {
                    if let exportTemplate = viewModel.makeTemplate(for: effectiveSelection) {
                        ShareLink(
                            item: ShareableClearDictTemplate(template: exportTemplate),
                            preview: SharePreview(
                                exportTemplate.suggestedFileName,
                                image: Image(systemName: "text.book.closed")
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
            "Clear \(activeDictionaryName) Terms?",
            isPresented: $showClearConfirmation
        ) {
            Button("Clear Terms", role: .destructive) {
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
                if dynamicTypeSize.isAccessibilitySize {
                    VStack(alignment: .leading, spacing: 8) {
                        emptyStateActionButtons(
                            primaryTitle: primaryTitle,
                            singleLine: false,
                            onPrimaryAction: onPrimaryAction
                        )
                    }
                } else {
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 10) {
                            emptyStateActionButtons(
                                primaryTitle: primaryTitle,
                                singleLine: true,
                                onPrimaryAction: onPrimaryAction
                            )
                        }
                        VStack(alignment: .leading, spacing: 8) {
                            emptyStateActionButtons(
                                primaryTitle: primaryTitle,
                                singleLine: false,
                                onPrimaryAction: onPrimaryAction
                            )
                        }
                    }
                }
            }
        }
        .padding(.vertical, 6)
    }

    @ViewBuilder
    private func emptyStateActionButtons(
        primaryTitle: String,
        singleLine: Bool,
        onPrimaryAction: @escaping () -> Void
    ) -> some View {
        let shape = RoundedRectangle(
            cornerRadius: singleLine ? 999 : 16,
            style: .continuous
        )

        Button(action: onPrimaryAction) {
            HStack(spacing: 6) {
                Image(systemName: "plus")
                    .accessibilityHidden(true)
                Text(primaryTitle)
                    .multilineTextAlignment(.leading)
            }
            .font(.footnote.weight(.semibold))
            .lineLimit(singleLine ? 1 : nil)
            .fixedSize(horizontal: singleLine, vertical: true)
            .foregroundStyle(AppTheme.textContrast)
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .frame(maxWidth: singleLine ? nil : .infinity, minHeight: 44, alignment: singleLine ? .center : .leading)
            .background(AppTheme.bgContrast, in: shape)
            .contentShape(Rectangle())
        }
        .buttonStyle(PlainActionButtonStyle())

        Button {
            isImportingTemplate = true
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "square.and.arrow.down")
                    .accessibilityHidden(true)
                Text("Import Template")
                    .multilineTextAlignment(.leading)
            }
            .font(.footnote.weight(.medium))
            .lineLimit(singleLine ? 1 : nil)
            .fixedSize(horizontal: singleLine, vertical: true)
            .foregroundStyle(AppTheme.textBase)
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .frame(maxWidth: singleLine ? nil : .infinity, minHeight: 44, alignment: singleLine ? .center : .leading)
            .background(AppTheme.layer02, in: shape)
            .contentShape(Rectangle())
        }
        .buttonStyle(PlainActionButtonStyle())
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
    let initialTerm: String
    let initialRule: String
    let onSave: (String, String) -> Void
    let onDelete: (() -> Void)?

    @Environment(\.dismiss) private var dismiss
    @FocusState private var focusedField: Field?
    @State private var term: String
    @State private var rule: String
    @State private var showDiscardConfirmation = false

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

    private var hasUnsavedChanges: Bool {
        term != initialTerm || rule != initialRule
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
                    Button("Cancel") {
                        if hasUnsavedChanges {
                            showDiscardConfirmation = true
                        } else {
                            dismiss()
                        }
                    }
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
            .interactiveDismissDisabled(hasUnsavedChanges)
            .confirmationDialog(
                "Discard unsaved changes?",
                isPresented: $showDiscardConfirmation,
                titleVisibility: .visible
            ) {
                Button("Discard Changes", role: .destructive) {
                    dismiss()
                }
                Button("Keep Editing", role: .cancel) {}
            }
        }
    }
}

private struct CustomDictionaryConfigSheet: View {
    let title: String
    let initialName: String
    let initialStylesSet: Set<DictationStyle>
    let onSave: (String, [DictationStyle]) -> Void
    let onDelete: (() -> Void)?

    @Environment(\.dismiss) private var dismiss
    @State private var name: String
    @State private var selectedStyles: Set<DictationStyle>
    @State private var showDeleteConfirmation = false
    @State private var showDiscardConfirmation = false

    init(
        title: String,
        initialName: String,
        initialLinkedStyles: [DictationStyle],
        onSave: @escaping (String, [DictationStyle]) -> Void,
        onDelete: (() -> Void)?
    ) {
        self.title = title
        self.initialName = initialName
        self.initialStylesSet = Set(initialLinkedStyles)
        self.onSave = onSave
        self.onDelete = onDelete
        _name = State(initialValue: initialName)
        _selectedStyles = State(initialValue: Set(initialLinkedStyles))
    }

    private var canSave: Bool {
        !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var hasUnsavedChanges: Bool {
        name != initialName || selectedStyles != initialStylesSet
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
                    Button("Cancel") {
                        if hasUnsavedChanges {
                            showDiscardConfirmation = true
                        } else {
                            dismiss()
                        }
                    }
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
            .interactiveDismissDisabled(hasUnsavedChanges)
            .confirmationDialog(
                "Discard unsaved changes?",
                isPresented: $showDiscardConfirmation,
                titleVisibility: .visible
            ) {
                Button("Discard Changes", role: .destructive) {
                    dismiss()
                }
                Button("Keep Editing", role: .cancel) {}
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
                Image(systemName: template.kind == .snippets ? "text.quote" : "text.book.closed")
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

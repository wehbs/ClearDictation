import ClearDictationKit
import SwiftUI
import UniformTypeIdentifiers

struct SnippetsView: View {
    private enum ActiveSheet: Identifiable {
        case addSnippet
        case editSnippet(DictationSnippet)

        var id: String {
            switch self {
            case .addSnippet: "addSnippet"
            case .editSnippet(let snippet): "editSnippet-\(snippet.id.uuidString)"
            }
        }
    }

    @Bindable var viewModel: AppViewModel
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    @State private var searchText = ""
    @State private var activeSheet: ActiveSheet?
    @State private var isImportingTemplate = false
    @State private var showClearConfirmation = false

    private var filteredSnippets: [DictationSnippet] {
        let all = viewModel.sortedSnippets
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return all }
        return all.filter {
            $0.trigger.localizedCaseInsensitiveContains(query)
                || $0.expansion.localizedCaseInsensitiveContains(query)
        }
    }

    var body: some View {
        let allSnippets = viewModel.sortedSnippets
        let snippets = filteredSnippets

        List {
            Section {
                if snippets.isEmpty {
                    emptyStateRow(
                        title: allSnippets.isEmpty ? "No Voice Snippets Yet" : "No Matching Snippets",
                        subtitle: allSnippets.isEmpty
                            ? "Expand spoken shortcuts like \"my email\" or \"my calendar link\" into exact text during cleanup."
                            : "Try a different search term or add a new voice snippet.",
                        showActions: allSnippets.isEmpty
                    )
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
                            Button {
                                viewModel.copyToClipboard(snippet.expansion, toast: "Copied replacement")
                            } label: {
                                Label("Copy Replacement", systemImage: "doc.on.doc")
                            }
                            Divider()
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
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .scrollDismissesKeyboard(.interactively)
        .background(AppTheme.bgDeep.ignoresSafeArea())
        .navigationTitle("Snippets")
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text: $searchText, prompt: "Search snippets")
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                // Primary Add action placed first so it sits at the top of iPhone Duo's vertical rail.
                Button {
                    activeSheet = .addSnippet
                } label: {
                    Label("Add Snippet", systemImage: "plus")
                }

                // Distinct Share & Import icon (reserving bare ellipsis for system overflow on iPhone Duo).
                Menu {
                    if let exportTemplate = viewModel.makeSnippetsTemplate() {
                        ShareLink(
                            item: ShareableClearDictTemplate(template: exportTemplate),
                            preview: SharePreview(
                                exportTemplate.suggestedFileName,
                                image: Image(systemName: "text.quote")
                            )
                        ) {
                            Label("Share Snippets…", systemImage: "square.and.arrow.up")
                        }
                    }

                    Button {
                        isImportingTemplate = true
                    } label: {
                        Label("Import Template…", systemImage: "square.and.arrow.down")
                    }
                } label: {
                    Label("Share & Import", systemImage: "square.and.arrow.up")
                }
            }
        }
        .onAppear {
            viewModel.refreshLiveState()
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
                }
            }
            .tint(AppTheme.textBase)
            .presentationDetents([.medium, .large])
            .presentationDragIndicator(.visible)
        }
        .alert("Clear All Voice Snippets?", isPresented: $showClearConfirmation) {
            Button("Clear Snippets", role: .destructive) {
                viewModel.clearSnippets()
            }
            Button("Cancel", role: .cancel) {}
        }
    }

    @ViewBuilder
    private func emptyStateRow(
        title: String,
        subtitle: String,
        showActions: Bool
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
                        emptyStateActionButtons(singleLine: false)
                    }
                } else {
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 10) {
                            emptyStateActionButtons(singleLine: true)
                        }
                        VStack(alignment: .leading, spacing: 8) {
                            emptyStateActionButtons(singleLine: false)
                        }
                    }
                }
            }
        }
        .padding(.vertical, 6)
    }

    @ViewBuilder
    private func emptyStateActionButtons(singleLine: Bool) -> some View {
        let shape = RoundedRectangle(
            cornerRadius: singleLine ? 999 : 16,
            style: .continuous
        )

        Button {
            activeSheet = .addSnippet
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "plus")
                    .accessibilityHidden(true)
                Text("Add Snippet")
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
}

private struct SnippetEditorSheet: View {
    private enum Field {
        case trigger, expansion
    }

    let title: String
    let initialTrigger: String
    let initialExpansion: String
    let onSave: (String, String) -> Void
    let onDelete: (() -> Void)?

    @Environment(\.dismiss) private var dismiss
    @FocusState private var focusedField: Field?
    @State private var trigger: String
    @State private var expansion: String
    @State private var showDiscardConfirmation = false

    init(
        title: String,
        initialTrigger: String,
        initialExpansion: String,
        onSave: @escaping (String, String) -> Void,
        onDelete: (() -> Void)?
    ) {
        self.title = title
        self.initialTrigger = initialTrigger
        self.initialExpansion = initialExpansion
        self.onSave = onSave
        self.onDelete = onDelete
        _trigger = State(initialValue: initialTrigger)
        _expansion = State(initialValue: initialExpansion)
    }

    private var canSave: Bool {
        !trigger.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !expansion.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var hasUnsavedChanges: Bool {
        trigger != initialTrigger || expansion != initialExpansion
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
                        onSave(trigger, expansion)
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

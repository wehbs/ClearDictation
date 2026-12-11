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
                    if allSnippets.isEmpty {
                        LibraryStart(title: "Turn a phrase into longer text", action: "Add Snippet") {
                            activeSheet = .addSnippet
                        }
                    } else {
                        Text("No matching snippets").foregroundStyle(AppTheme.textMuted)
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
                    Text("Turn on cleanup in Settings to use snippets.")
                        .font(.footnote)
                        .foregroundStyle(AppTheme.textFaint)
                } else if !viewModel.isAppleCleanupSupported {
                    Text("Snippets require Apple Intelligence.")
                        .font(.footnote)
                        .foregroundStyle(AppTheme.textFaint)
                }
            }
            .listRowBackground(snippets.isEmpty ? Color.clear : AppTheme.bgBase)
            .listRowSeparatorTint(AppTheme.borderWeak)
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .scrollDismissesKeyboard(.interactively)
        .background(AppTheme.bgDeep.ignoresSafeArea())
        .navigationTitle("Snippets")
        .navigationBarTitleDisplayMode(.large)
        .searchable(text: $searchText, prompt: "Search snippets")
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                if !allSnippets.isEmpty {
                    Button("Add Snippet", systemImage: "plus") { activeSheet = .addSnippet }
                }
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
                    if !allSnippets.isEmpty {
                        Divider()
                        Button("Clear Snippets", systemImage: "trash", role: .destructive) {
                            showClearConfirmation = true
                        }
                    }
                } label: {
                    Label("Snippet Actions", systemImage: "ellipsis")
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
                        title: "Add Snippet",
                        initialTrigger: "",
                        initialExpansion: "",
                        onSave: { trigger, expansion in
                            viewModel.upsertSnippet(id: nil, trigger: trigger, expansion: expansion)
                        },
                        onDelete: nil
                    )

                case .editSnippet(let snippet):
                    SnippetEditorSheet(
                        title: "Edit Snippet",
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
            .tint(AppTheme.accent)
            .presentationDetents([.medium, .large])
            .presentationDragIndicator(.visible)
        }
        .alert("Clear All Snippets?", isPresented: $showClearConfirmation) {
            Button("Clear Snippets", role: .destructive) {
                viewModel.clearSnippets()
            }
            Button("Cancel", role: .cancel) {}
        }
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
                PlainSectionHeader(title: "Say")
                PlainCard {
                    TextField(
                        "",
                        text: $trigger,
                        prompt: Text("My email").foregroundStyle(AppTheme.textFaint)
                    )
                    .font(.body)
                    .foregroundStyle(AppTheme.textBase)
                    .submitLabel(.next)
                    .focused($focusedField, equals: .trigger)
                    .onSubmit { focusedField = .expansion }
                    .padding(16)
                    .accessibilityLabel("Spoken trigger")
                }

                PlainSectionHeader(title: "Insert")
                PlainCard {
                    TextField(
                        "",
                        text: $expansion,
                        prompt: Text("me@example.com").foregroundStyle(AppTheme.textFaint),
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

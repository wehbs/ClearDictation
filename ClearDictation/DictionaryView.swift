import ClearDictationKit
import SwiftUI
import UIKit
import UIKit.UIGestureRecognizerSubclass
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

extension View {
    func templateImporter(isPresented: Binding<Bool>, viewModel: AppViewModel) -> some View {
        fileImporter(isPresented: isPresented, allowedContentTypes: [.clearDictTemplate, .json]) { result in
            switch result {
            case .success(let url):
                // Let the document picker dismiss before presenting the import preview.
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(150))
                    viewModel.importTemplate(fromFileURL: url, cleanInboxCopy: false)
                }
            case .failure(let error):
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(150))
                    viewModel.presentImportError(error)
                }
            }
        }
    }
}

struct DictionaryPills: View {
    let dictionaries: [CustomDictionary]
    @Binding var selection: DictionarySelection
    var generalCount: Int?
    var onCreate: (() -> Void)?

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    dictionaryPill("General", count: generalCount, target: .general)
                    ForEach(dictionaries) { dictionary in
                        dictionaryPill(
                            dictionary.name,
                            count: generalCount == nil ? nil : dictionary.entries.count,
                            target: .custom(dictionary.id)
                        )
                    }
                    if let onCreate {
                        Button(action: onCreate) {
                            HStack(spacing: 5) {
                                Image(systemName: "plus").font(.footnote.weight(.semibold))
                                Text("New").font(.subheadline.weight(.medium))
                            }
                            .foregroundStyle(AppTheme.accent)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8)
                            .overlay(Capsule().strokeBorder(AppTheme.borderStrong))
                            .frame(minHeight: 44)
                            .contentShape(Rectangle())
                        }
                        .accessibilityLabel("New Dictionary")
                    }
                }
                .buttonStyle(PlainActionButtonStyle())
            }
            .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
            .scrollEdgeEffectHidden(true, for: .all)
            .onChange(of: selection, initial: true) { _, selected in
                proxy.scrollTo(selected)
            }
        }
    }

    private func dictionaryPill(_ title: String, count: Int?, target: DictionarySelection) -> some View {
        let active = selection == target
        return Button {
            selection = target
        } label: {
            HStack(spacing: 6) {
                Text(title)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
                    .frame(maxWidth: target == .general ? nil : 160)
                    .truncationMode(.middle)
                if let count, count > 0 {
                    Text("\(count)")
                        .font(.caption.monospacedDigit().weight(.medium))
                        .foregroundStyle(active ? AppTheme.textContrast.opacity(0.75) : AppTheme.textMuted)
                        .accessibilityHidden(true)
                }
            }
            .foregroundStyle(active ? AppTheme.textContrast : AppTheme.textBase)
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(active ? AppTheme.accent : AppTheme.layer01, in: Capsule())
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .accessibilityLabel(title)
        .accessibilityValue(count.map { $0 == 1 ? "1 term" : "\($0) terms" } ?? "")
        .accessibilityAddTraits(active ? .isSelected : [])
        .scrollTransition(.interactive, axis: .horizontal) { content, phase in
            content.opacity(phase.isIdentity ? 1 : 0.25)
        }
        .id(target)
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

        var isTermEditor: Bool {
            switch self {
            case .addWord, .editWord:
                true
            case .createDictionary, .editDictionary:
                false
            }
        }
    }

    @Bindable var viewModel: AppViewModel

    @State private var searchText = ""
    @State private var activeSheet: ActiveSheet?
    @State private var isImportingTemplate = false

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
        let allEntries = allEntriesInSelection
        LibraryPage(title: "Dictionary") {
            Section {
                DictionaryPills(
                    dictionaries: viewModel.config.customDictionaries,
                    selection: Binding(get: { effectiveSelection }, set: { selection = $0 }),
                    generalCount: viewModel.config.vocabulary.count
                ) {
                    activeSheet = .createDictionary
                }
                .listRowBackground(Color.clear)
                .listRowInsets(EdgeInsets())
                .listRowSeparator(.hidden)

                if let custom = selectedCustomDictionary {
                    Button {
                        activeSheet = .editDictionary(custom)
                    } label: {
                        HStack {
                            HStack(spacing: 7) {
                                Image(systemName: "pencil.and.scribble")
                                Text(custom.linkedStyles.isEmpty ? "No linked styles" : custom.linkedStylesSummary)
                                    .multilineTextAlignment(.leading)
                            }
                            .foregroundStyle(AppTheme.textMuted)
                            Spacer()
                            Text("Edit Dictionary")
                                .foregroundStyle(AppTheme.accent)
                                .layoutPriority(1)
                        }
                        .font(.subheadline)
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(PlainActionButtonStyle())
                    .listRowBackground(Color.clear)
                    .listRowInsets(EdgeInsets())
                    .accessibilityLabel("Edit \(custom.name) Dictionary")
                    .accessibilityValue(custom.linkedStylesSummary)
                }
            }

            if !allEntries.isEmpty || !searchText.isEmpty {
                LibrarySearch(text: $searchText, prompt: "Search terms")
            }

            vocabularyListSections(allEntries: allEntries)
        }
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                if !allEntries.isEmpty {
                    Button("Add Term", systemImage: "plus") { activeSheet = .addWord }
                }
                LibraryTemplateMenu(
                    title: "Dictionary Options",
                    template: searchText.isEmpty ? viewModel.makeTemplate(for: effectiveSelection) : nil
                ) {
                    isImportingTemplate = true
                }
            }
        }
        .onAppear {
            viewModel.refreshLiveState()
            if viewModel.config.transcriptionEngine == .cohereNano {
                CompanionPronunciationWarmup.shared.prewarmForDictionary()
            }
        }
        .onChange(of: viewModel.selectedDictionarySelection) { _, _ in
            searchText = ""
        }
        .templateImporter(isPresented: $isImportingTemplate, viewModel: viewModel)
        .sheet(item: $activeSheet) { sheet in
            Group {
                switch sheet {
                case .addWord:
                    DictionaryEditorSheet(
                        title: "Add to \(activeDictionaryName)",
                        termPlaceholder: selectedCustomDictionary == nil ? "Katerina" : "Asana",
                        initialTerm: "",
                        initialRule: "",
                        transcriptionEngine: viewModel.config.transcriptionEngine,
                        languageCode: viewModel.config.language,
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
                        title: "Edit Term",
                        termPlaceholder: "Target spelling",
                        initialTerm: item.term,
                        initialRule: item.rule,
                        transcriptionEngine: viewModel.config.transcriptionEngine,
                        languageCode: viewModel.config.language,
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
            .tint(AppTheme.accent)
            .presentationDetents(sheet.isTermEditor ? [.height(640), .large] : [.large])
            .presentationDragIndicator(sheet.isTermEditor ? .visible : .automatic)
        }
    }

    // MARK: - List Content Sections

    @ViewBuilder
    private func vocabularyListSections(allEntries: [DictionaryEntryItem]) -> some View {
        let entries = filteredEntries(from: allEntries)
        let destinations = moveDestinations

        Section {
            if entries.isEmpty {
                if allEntries.isEmpty {
                    LibraryStart(action: "Add Term") {
                        activeSheet = .addWord
                    }
                } else {
                    LibraryMessage(text: "No matching terms")
                }
            } else {
                ForEach(entries) { entry in
                    Button {
                        activeSheet = .editWord(DictionaryEntryItem(term: entry.term, rule: entry.rule))
                    } label: {
                        LibraryRowLabel(title: entry.term, detail: entry.rule)
                    }
                    .buttonStyle(PlainRowButtonStyle())
                    .swipeToDelete {
                        viewModel.deleteVocabularyTerm(entry.term, in: effectiveSelection)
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
        .listRowBackground(entries.isEmpty ? Color.clear : AppTheme.bgBase)
        .listRowSeparatorTint(AppTheme.borderWeak)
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
    let initialContextRule: String
    let initialPronunciationAliases: [String]
    let transcriptionEngine: TranscriptionEngine
    let languageCode: String
    let onSave: (String, String) -> Void
    let onDelete: (() -> Void)?

    @Environment(\.dismiss) private var dismiss
    @FocusState private var focusedField: Field?
    @State private var term: String
    @State private var contextRule: String
    @State private var pronunciationAliases: [String]
    @State private var recorder = DictionaryPronunciationRecorder()
    @State private var pronunciationWarmup = CompanionPronunciationWarmup.shared
    @State private var isPressingMic = false

    init(
        title: String,
        termPlaceholder: String,
        initialTerm: String,
        initialRule: String,
        transcriptionEngine: TranscriptionEngine,
        languageCode: String,
        onSave: @escaping (String, String) -> Void,
        onDelete: (() -> Void)?
    ) {
        self.title = title
        self.termPlaceholder = termPlaceholder
        self.initialTerm = initialTerm
        self.initialRule = initialRule
        self.transcriptionEngine = transcriptionEngine
        self.languageCode = languageCode
        self.onSave = onSave
        self.onDelete = onDelete
        let parsed = LocalCleanupSpanRetriever.parsePronunciationRule(initialRule)
        self.initialContextRule = parsed.context
        self.initialPronunciationAliases = parsed.aliases
        _term = State(initialValue: initialTerm)
        _contextRule = State(initialValue: parsed.context)
        _pronunciationAliases = State(initialValue: parsed.aliases)
    }

    private var combinedRule: String {
        LocalCleanupSpanRetriever.formatPronunciationRule(
            context: contextRule,
            aliases: pronunciationAliases
        )
    }

    private var canSave: Bool {
        !term.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !recorder.isBusy
    }

    private var hasUnsavedChanges: Bool {
        term != initialTerm
            || contextRule != initialContextRule
            || pronunciationAliases != initialPronunciationAliases
    }

    var body: some View {
        EditorPage(
            title: title,
            canSave: canSave,
            hasUnsavedChanges: hasUnsavedChanges,
            onSave: {
                recorder.cancel()
                onSave(term, combinedRule)
            }
        ) {
            PlainSectionHeader(title: "Spelling")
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

            PlainSectionHeader(title: "Context")
            PlainCard {
                TextField(
                    "",
                    text: $contextRule,
                    prompt: Text("Optional meaning or context (e.g. my dog's name)").foregroundStyle(AppTheme.textFaint),
                    axis: .vertical
                )
                .font(.subheadline)
                .foregroundStyle(AppTheme.textBase)
                .lineLimit(2...5)
                .focused($focusedField, equals: .rule)
                .padding(16)
                .accessibilityLabel("Context or meaning")
            }

            PlainSectionHeader(title: "Sounds Like (Optional)")
            PlainCard {
                VStack(alignment: .leading, spacing: 0) {
                    if !pronunciationAliases.isEmpty {
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 8) {
                                ForEach(pronunciationAliases, id: \.self) { alias in
                                    HStack(spacing: 6) {
                                        Text("“\(alias)”")
                                            .font(.subheadline.weight(.medium))
                                            .foregroundStyle(AppTheme.textBase)
                                        Button {
                                            pronunciationAliases.removeAll { $0 == alias }
                                        } label: {
                                            Image(systemName: "xmark.circle.fill")
                                                .font(.footnote)
                                                .foregroundStyle(AppTheme.textMuted)
                                        }
                                        .buttonStyle(.plain)
                                        .accessibilityLabel("Remove pronunciation \(alias)")
                                    }
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 7)
                                    .background(AppTheme.layer01, in: Capsule())
                                }
                            }
                            .padding(.horizontal, 16)
                            .padding(.vertical, 12)
                        }
                        PlainDivider()
                    }

                    HStack(spacing: 12) {
                        ZStack {
                            Circle()
                                .fill(recorder.phase == .recording ? AppTheme.danger : AppTheme.layer01)
                                .frame(width: 38, height: 38)
                            if recorder.phase == .transcribing {
                                ProgressView()
                                    .controlSize(.small)
                            } else {
                                Image(systemName: "mic.fill")
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(recorder.phase == .recording ? Color.white : AppTheme.textBase)
                            }
                        }
                        .scaleEffect(recorder.phase == .recording ? 1.06 : 1.0)
                        .animation(.easeOut(duration: 0.14), value: recorder.phase == .recording)
                        .accessibilityHidden(true)

                        VStack(alignment: .leading, spacing: 2) {
                            if transcriptionEngine == .cohereNano,
                               recorder.phase == .transcribing,
                               pronunciationWarmup.isWarmingUp,
                               let warmupStart = pronunciationWarmup.warmupStartedAt {
                                TimelineView(.periodic(from: warmupStart, by: 1.0)) { context in
                                    let elapsed = max(0, Int(context.date.timeIntervalSince(warmupStart)))
                                    let showOneTime = pronunciationWarmup.isColdCompiling || elapsed >= 2
                                    Text(showOneTime ? "Preparing Cohere Nano (one-time)…" : micPrimaryLabel)
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(AppTheme.textBase)
                                    Text(
                                        showOneTime
                                            ? (elapsed >= 1 ? "Optimizing speech model on device… \(elapsed)s" : "Optimizing speech model on device…")
                                            : micSecondaryLabel
                                    )
                                        .font(.caption)
                                        .monospacedDigit()
                                        .foregroundStyle(AppTheme.textMuted)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                            } else if transcriptionEngine == .cohereNano,
                                      recorder.phase == .idle,
                                      pronunciationWarmup.isColdCompiling,
                                      let warmupStart = pronunciationWarmup.warmupStartedAt {
                                Text(micPrimaryLabel)
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(AppTheme.textBase)
                                TimelineView(.periodic(from: warmupStart, by: 1.0)) { context in
                                    let elapsed = max(0, Int(context.date.timeIntervalSince(warmupStart)))
                                    Text(elapsed >= 1 ? "Preparing Cohere Nano (one-time)… \(elapsed)s" : "Preparing Cohere Nano (one-time)…")
                                        .font(.caption)
                                        .monospacedDigit()
                                        .foregroundStyle(AppTheme.textMuted)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                            } else {
                                Text(micPrimaryLabel)
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(recorder.phase == .recording ? AppTheme.danger : AppTheme.textBase)
                                Text(micSecondaryLabel)
                                    .font(.caption)
                                    .foregroundStyle(AppTheme.textMuted)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        Spacer(minLength: 8)
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)
                    .background(isPressingMic && recorder.phase != .transcribing ? AppTheme.layer01.opacity(0.45) : Color.clear)
                    .contentShape(Rectangle())
                    .overlay {
                        InstantHoldTouchOverlay(
                            isEnabled: recorder.phase != .transcribing,
                            onPressChanged: { pressed in
                                isPressingMic = pressed
                                guard recorder.phase != .transcribing else { return }
                                if pressed {
                                    focusedField = nil
                                    recorder.beginHoldToRecord(
                                        targetTerm: term,
                                        engine: transcriptionEngine,
                                        languageCode: languageCode
                                    ) { alias in
                                        let key = LocalCleanupSpanRetriever.cleanAlnum(alias)
                                        if !pronunciationAliases.contains(where: { LocalCleanupSpanRetriever.cleanAlnum($0) == key }) {
                                            pronunciationAliases.append(alias)
                                        }
                                    }
                                } else {
                                    recorder.endHoldToRecord()
                                }
                            }
                        )
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityAddTraits(.isButton)
                    .accessibilityLabel(micPrimaryLabel)
                    .accessibilityHint("Press and hold while speaking, then release")
                    .accessibilityAction {
                        focusedField = nil
                        recorder.toggleRecording(
                            targetTerm: term,
                            engine: transcriptionEngine,
                            languageCode: languageCode
                        ) { alias in
                            let key = LocalCleanupSpanRetriever.cleanAlnum(alias)
                            if !pronunciationAliases.contains(where: { LocalCleanupSpanRetriever.cleanAlnum($0) == key }) {
                                pronunciationAliases.append(alias)
                            }
                        }
                    }

                    if let feedback = recorder.feedbackMessage {
                        PlainDivider()
                        Text(feedback)
                            .font(.footnote)
                            .foregroundStyle(recorder.feedbackIsError ? AppTheme.danger : AppTheme.textMuted)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.horizontal, 16)
                            .padding(.vertical, 11)
                    }
                }
            }

            if let onDelete {
                Button(role: .destructive) {
                    recorder.cancel()
                    onDelete()
                    dismiss()
                } label: {
                    Text("Delete Term")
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
        .onAppear {
            if transcriptionEngine == .cohereNano {
                pronunciationWarmup.prewarmForDictionary()
            }
            recorder.prepareForInstantHold()
        }
        .onDisappear {
            isPressingMic = false
            recorder.cancel()
        }
    }

    private var micPrimaryLabel: String {
        switch recorder.phase {
        case .recording:
            "Listening… Release when done"
        case .transcribing:
            "Listening to how speech hears it…"
        case .idle:
            pronunciationAliases.isEmpty ? "Hold to record" : "Hold to record another"
        }
    }

    private var micSecondaryLabel: String {
        switch recorder.phase {
        case .recording:
            "Say the word clearly, then let go"
        case .transcribing:
            "Checking how \(transcriptionEngine.shortName) transcribes your voice"
        case .idle:
            "Press and hold while saying it once — captures what \(transcriptionEngine.shortName) hears"
        }
    }
}

/// Zero-delay touch-down/touch-up overlay that bypasses `UIScrollView.delaysContentTouches`
/// (~150 ms) so press-and-hold pronunciation recording fires on the exact touch-down frame.
private struct InstantHoldTouchOverlay: UIViewRepresentable {
    let isEnabled: Bool
    let onPressChanged: @MainActor (Bool) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onPressChanged: onPressChanged)
    }

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.backgroundColor = .clear
        view.isAccessibilityElement = false
        let recognizer = ImmediateHoldGestureRecognizer(
            target: context.coordinator,
            action: #selector(Coordinator.handleHold(_:))
        )
        recognizer.cancelsTouchesInView = true
        recognizer.delaysTouchesBegan = false
        recognizer.delaysTouchesEnded = false
        recognizer.isEnabled = isEnabled
        view.addGestureRecognizer(recognizer)
        context.coordinator.recognizer = recognizer
        return view
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        context.coordinator.onPressChanged = onPressChanged
        context.coordinator.recognizer?.isEnabled = isEnabled
    }

    @MainActor
    final class Coordinator: NSObject {
        var onPressChanged: @MainActor (Bool) -> Void
        weak var recognizer: ImmediateHoldGestureRecognizer?
        private var isPressed = false

        init(onPressChanged: @escaping @MainActor (Bool) -> Void) {
            self.onPressChanged = onPressChanged
        }

        @objc func handleHold(_ sender: ImmediateHoldGestureRecognizer) {
            let nextPressed: Bool
            switch sender.state {
            case .began, .changed:
                nextPressed = true
            case .ended, .cancelled, .failed:
                nextPressed = false
            default:
                return
            }
            guard nextPressed != isPressed else { return }
            isPressed = nextPressed
            onPressChanged(nextPressed)
        }
    }
}

private final class ImmediateHoldGestureRecognizer: UIGestureRecognizer {
    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesBegan(touches, with: event)
        if state == .possible {
            state = .began
        }
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesMoved(touches, with: event)
        if state == .began || state == .changed {
            state = .changed
        }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesEnded(touches, with: event)
        if state == .began || state == .changed {
            state = .ended
        }
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesCancelled(touches, with: event)
        if state == .began || state == .changed {
            state = .cancelled
        }
    }

    override func canBePrevented(by preventingGestureRecognizer: UIGestureRecognizer) -> Bool {
        false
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
        EditorPage(
            title: title,
            canSave: canSave,
            hasUnsavedChanges: hasUnsavedChanges,
            onSave: { onSave(name, CustomDictionary.normalizedStyles(Array(selectedStyles))) }
        ) {
            PlainSectionHeader(title: "Dictionary Name")
            PlainCard {
                TextField(
                    "",
                    text: $name,
                    prompt: Text("Clients").foregroundStyle(AppTheme.textFaint)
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
                            Text(style.displayName)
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

// MARK: - Template Import Preview Sheet

struct TemplateImportSheet: View {
    private enum DictionaryImportMode: String, CaseIterable, Identifiable {
        case addAsNew = "New Dictionary"
        case merge = "Merge Existing"

        var id: String { rawValue }
    }

    @Bindable var viewModel: AppViewModel
    let template: ClearDictTemplate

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
        EditorPage(
            title: template.kind == .snippets ? "Import Snippets" : "Import Dictionary",
            actionTitle: "Import",
            canSave: canImport,
            onSave: performImport
        ) {
            headerSummaryCard

            if template.kind == .dictionary {
                dictionaryImportOptions
            } else {
                snippetsImportOptions
            }

            previewSection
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
                    prompt: Text("Clients").foregroundStyle(AppTheme.textFaint)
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
            DictionaryPills(dictionaries: viewModel.config.customDictionaries, selection: $mergeDestination)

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

    private func mergeStatusCard(
        summary: ClearDictTemplate.MergeSummary,
        conflictCount: Int,
        noun: String
    ) -> some View {
        PlainCard {
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 8) {
                    Image(systemName: summary.totalChanges > 0 ? "square.and.arrow.down" : "checkmark")
                        .font(.footnote.weight(.medium))
                        .foregroundStyle(AppTheme.textMuted)
                        .accessibilityHidden(true)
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
                    .tint(nil)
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

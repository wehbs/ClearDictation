import ClearDictationKit
import Foundation
import Testing
@testable import ClearDictation

@MainActor
final class FeedbackTests {
    private let suite = "test.cleardictation.feedback.\(UUID())"
    private let store: DictationSettingsStore
    private let model: AppViewModel

    init() {
        store = DictationSettingsStore(suiteName: suite)
        model = AppViewModel(
            settingsStore: store,
            micPermission: .granted,
            isKeyboardEnabled: true,
            appleAvailability: .available,
            pccAvailability: .available(approachingLimit: false)
        )
        model.config.hapticsEnabled = false
    }

    deinit {
        UserDefaults.standard.removePersistentDomain(forName: suite)
    }

    @Test("Clearing the scratchpad empties the draft immediately")
    func scratchpadClear() {
        model.playgroundText = "Before"
        model.clearScratchpad()
        #expect(model.playgroundText.isEmpty)
        #expect(model.importErrorMessage == nil)
    }

    @Test("Rapid deletions undo newest first via system UndoManager")
    func consecutiveDeletes() throws {
        let manager = UndoManager()
        manager.groupsByEvent = false
        model.undoManager = manager
        model.upsertVocabularyTerm(term: "Sample", rule: "Example")
        model.upsertSnippet(trigger: "hours", expansion: "Open 9–5")
        let id = try #require(model.config.snippets.first?.id)

        manager.beginUndoGrouping()
        model.deleteVocabularyTerm("Sample")
        manager.endUndoGrouping()

        manager.beginUndoGrouping()
        model.deleteSnippet(id: id)
        manager.endUndoGrouping()

        #expect(model.config.snippets.isEmpty)
        #expect(model.config.vocabulary["Sample"] == nil)

        manager.undo()
        #expect(model.config.snippets.first?.id == id)
        #expect(model.config.vocabulary["Sample"] == nil)

        manager.undo()
        #expect(model.config.vocabulary["Sample"] == "Example")
    }

    @Test("Undo cannot overwrite replacements with the same term or trigger")
    func replacedEntries() throws {
        let manager = UndoManager()
        model.undoManager = manager
        model.upsertVocabularyTerm(term: "Sample", rule: "Old")
        model.deleteVocabularyTerm("Sample")
        model.upsertVocabularyTerm(term: "sample", rule: "New")
        manager.undo()
        #expect(model.config.vocabulary["sample"] == "New")
        #expect(model.config.vocabulary["Sample"] == nil)

        model.upsertSnippet(trigger: "hours", expansion: "Old")
        let id = try #require(model.config.snippets.first?.id)
        model.deleteSnippet(id: id)
        model.upsertSnippet(trigger: "Hours", expansion: "New")
        manager.undo()
        #expect(model.config.snippets.map(\.expansion) == ["New"])
    }

    @Test("Clearing history invalidates its outstanding deletes")
    func clearedHistory() {
        let manager = UndoManager()
        model.undoManager = manager
        let item = DictationHistoryItem(
            rawTranscript: "sample", cleanedText: "Sample.", provider: .applePrivateCloud,
            model: "Test", transcriptionMs: 10, cleanupMs: 10
        )
        store.appendHistory(item)
        model.refreshHistory()
        model.deleteHistoryItem(item)
        model.clearHistory()
        manager.undo()
        #expect(store.loadHistory().isEmpty)
    }

    @Test("Invalid template import surfaces an alert error message")
    func importErrorAlert() throws {
        let badFile = FileManager.default.temporaryDirectory
            .appendingPathComponent("invalid-\(UUID().uuidString).cleardict")
        try Data("not json".utf8).write(to: badFile)
        defer { try? FileManager.default.removeItem(at: badFile) }

        model.importTemplate(fromFileURL: badFile)
        #expect(model.activeRootSheet == nil)
        #expect(model.importErrorMessage != nil)
    }
}

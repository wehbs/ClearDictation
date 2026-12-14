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

    @Test("Visible edits and settings changes need no confirmation banner")
    func quietEdits() {
        model.selectTranscriptionEngine(.appleSpeech)
        model.selectProvider(.appleIntelligence)
        model.selectStyle(.conciseChat)
        model.config.customInstructions = "Test"
        model.clearCustomInstructions()
        let dictionary = model.createCustomDictionary(name: "Travel", linkedStyles: [])
        model.updateCustomDictionary(id: dictionary.id, name: "Trips", linkedStyles: [])
        model.deleteCustomDictionary(id: dictionary.id)
        model.upsertVocabularyTerm(term: "Sample", rule: "")
        model.upsertSnippet(trigger: "hours", expansion: "Open 9–5")
        model.clearHistory()
        #expect(model.toastMessage == nil)
    }

    @Test("Undo keeps its place and the draft preserves new typing")
    func scratchpadUndo() {
        model.playgroundText = "Before"
        model.clearScratchpad()
        model.selectStyle(.polishedEmail)
        model.showToast("Import failed", isError: true)
        model.playgroundText = " After"
        #expect(model.toastMessage == "Cleared")
        #expect(model.toastActionTitle == "Undo")
        #expect(!model.toastIsError)

        model.performToastAction()
        #expect(model.playgroundText == "Before After")
        #expect(model.toastMessage == "Import failed")
        #expect(model.toastIsError)
        #expect(model.toastActionTitle == nil)
    }

    @Test("Rapid deletions undo newest first with no extra restoration banner")
    func consecutiveDeletes() throws {
        model.upsertVocabularyTerm(term: "Sample", rule: "Example")
        model.upsertSnippet(trigger: "hours", expansion: "Open 9–5")
        let id = try #require(model.config.snippets.first?.id)
        model.deleteVocabularyTerm("Sample")
        model.deleteSnippet(id: id)
        #expect(model.toastMessage == "Deleted snippet")
        model.performToastAction()
        #expect(model.config.snippets.first?.id == id)
        #expect(model.toastMessage == "Deleted \"Sample\"")
        model.performToastAction()
        #expect(model.config.vocabulary["Sample"] == "Example")
        #expect(model.toastMessage == nil)
    }

    @Test("Undo cannot overwrite replacements with the same term or trigger")
    func replacedEntries() throws {
        let manager = UndoManager()
        model.undoManager = manager
        model.upsertVocabularyTerm(term: "Sample", rule: "Old")
        model.deleteVocabularyTerm("Sample")
        model.upsertVocabularyTerm(term: "sample", rule: "New")
        #expect(model.toastMessage == nil)
        manager.undo()
        #expect(model.config.vocabulary["sample"] == "New")
        #expect(model.config.vocabulary["Sample"] == nil)

        model.upsertSnippet(trigger: "hours", expansion: "Old")
        let id = try #require(model.config.snippets.first?.id)
        model.deleteSnippet(id: id)
        model.upsertSnippet(trigger: "Hours", expansion: "New")
        #expect(model.toastMessage == nil)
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
        #expect(model.toastMessage == "Deleted dictation")
        model.clearHistory()
        #expect(model.toastMessage == nil)
        manager.undo()
        #expect(store.loadHistory().isEmpty)
    }

    @Test("Imports and moves still show their destination")
    func destinationFeedback() {
        let dictionary = model.importDictionaryAsNew(
            from: .dictionary(name: "Travel", entries: ["Trip": ""]),
            name: "Travel", linkedStyles: []
        )
        #expect(model.toastMessage == "Imported Travel (1 term)")
        model.moveVocabularyTerm("Trip", rule: "", from: .custom(dictionary.id), to: .general)
        #expect(model.toastMessage == "Moved to General")
    }
}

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
    func clearedHistory() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("feedback-\(UUID().uuidString)", isDirectory: true)
        let export = root.appendingPathComponent(TemporaryExportFiles.historyFolder, isDirectory: true)
        try fm.createDirectory(at: export, withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: export.appendingPathComponent("history.json"))
        defer { try? fm.removeItem(at: root) }
        model.temporaryRoot = root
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
        #expect(!fm.fileExists(atPath: export.path))
    }

    @Test("Launch cleanup removes only leftover exports and pronunciation recordings")
    func launchCleanup() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("launch-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: root) }
        for folder in [TemporaryExportFiles.historyFolder, TemporaryExportFiles.templateFolder] {
            try fm.createDirectory(at: root.appendingPathComponent(folder), withIntermediateDirectories: true)
        }
        for name in ["dict-pronunciation-1.wav", "other.wav"] {
            try Data().write(to: root.appendingPathComponent(name))
        }
        TemporaryExportFiles.removeAll(in: root)
        #expect(try fm.contentsOfDirectory(atPath: root.path) == ["other.wav"])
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

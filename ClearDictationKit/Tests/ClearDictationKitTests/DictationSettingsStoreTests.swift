import Foundation
import Testing
@testable import ClearDictationKit

@Suite("DictationSettingsStore & HeldDictation")
struct DictationSettingsStoreTests {
    private func makeIsolatedStore() -> (store: DictationSettingsStore, suiteName: String) {
        let suiteName = "wehbellc.ClearDictation.tests.\(UUID().uuidString)"
        return (DictationSettingsStore(suiteName: suiteName), suiteName)
    }

    private func cleanupSuite(_ suiteName: String) {
        UserDefaults.standard.removePersistentDomain(forName: suiteName)
    }

    @Test("Config round-trips all fields cleanly")
    func configRoundTrip() {
        let (store, suiteName) = makeIsolatedStore()
        defer { cleanupSuite(suiteName) }

        #expect(store.loadConfig() == .default)

        let custom = DictationConfig(
            provider: .anthropic,
            model: "claude-sonnet-5-5",
            openAIServiceTier: .standard,
            reasoningEffort: .high,
            enablePromptCache: false,
            language: "es",
            vocabulary: ["Oso": "My dog", "Shamir": "My first name"],
            systemPrompt: "Custom prompt",
            voiceIsolation: false,
            hapticsEnabled: false
        )

        store.saveConfig(custom)
        #expect(store.loadConfig() == custom)
    }

    @Test("Partial config JSON decodes with sensible defaults")
    func partialConfigDecode() throws {
        let partialJSON = Data(#"{"provider":"gemini","language":"fr"}"#.utf8)
        let decoded = try JSONDecoder().decode(DictationConfig.self, from: partialJSON)

        #expect(decoded.provider == .gemini)
        #expect(decoded.model == CleanupProvider.gemini.defaultModel)
        #expect(decoded.language == "fr")
        #expect(decoded.enablePromptCache == true)
        #expect(decoded.reasoningEffort == .medium)
        #expect(decoded.saveHistory == true)
        #expect(decoded.systemPrompt == ClearDictationConstants.defaultSystemPrompt)
    }

    @Test("History appends newest-first, loads, and clears")
    func historyRoundTrip() {
        let (store, suiteName) = makeIsolatedStore()
        defer { cleanupSuite(suiteName) }

        #expect(store.loadHistory().isEmpty)

        let first = DictationHistoryItem(
            rawTranscript: "um first",
            cleanedText: "First.",
            provider: .openAI,
            model: "gpt-6.1-sol",
            transcriptionMs: 420,
            cleanupMs: 850,
            cachedInputTokens: 1080
        )
        let second = DictationHistoryItem(
            rawTranscript: "uh second",
            cleanedText: "Second.",
            provider: .anthropic,
            model: "claude-sonnet-5-5",
            transcriptionMs: 390,
            cleanupMs: 1120,
            cachedInputTokens: nil
        )

        store.appendHistory(first)
        store.appendHistory(second)

        let loaded = store.loadHistory()
        #expect(loaded.count == 2)
        #expect(loaded[0] == second)
        #expect(loaded[1] == first)

        store.deleteHistoryItem(id: second.id)
        let afterDelete = store.loadHistory()
        #expect(afterDelete.count == 1)
        #expect(afterDelete[0] == first)

        store.clearHistory()
        #expect(store.loadHistory().isEmpty)
    }

    @Test("Held dictation saves, loads, overwrites, and clears")
    func heldDictationLifecycle() {
        let (store, suiteName) = makeIsolatedStore()
        defer { cleanupSuite(suiteName) }

        #expect(store.loadHeldDictation() == nil)

        store.saveHeldDictation("Tell Sophie I am on my way.")
        let firstHeld = store.loadHeldDictation()
        #expect(firstHeld != nil)
        #expect(firstHeld?.text == "Tell Sophie I am on my way.")

        store.saveHeldDictation("Updated held dictation.")
        let secondHeld = store.loadHeldDictation()
        #expect(secondHeld?.text == "Updated held dictation.")
        #expect(secondHeld?.id != firstHeld?.id)

        store.clearHeldDictation()
        #expect(store.loadHeldDictation() == nil)
    }

    @Test("APIKeys resolves cleanup key and readiness per provider")
    func apiKeysReadiness() {
        let keys = APIKeys(groq: " gsk_123 ", openAI: "sk_oa", anthropic: "   ", gemini: "AIza_gm")

        #expect(keys.cleanupKey(for: .openAI) == "sk_oa")
        #expect(keys.cleanupKey(for: .anthropic) == "   ")
        #expect(keys.cleanupKey(for: .gemini) == "AIza_gm")

        #expect(keys.isReady(for: .openAI) == true)
        #expect(keys.isReady(for: .anthropic) == false)
        #expect(keys.isReady(for: .gemini) == true)

        let noGroq = APIKeys(groq: "", openAI: "sk_oa")
        #expect(noGroq.isReady(for: .openAI) == false)
    }
}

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
        #expect(DictationConfig.default.transcriptionEngine == .cohereNano)
        #expect(DictationConfig.default.provider == .applePrivateCloud)
        #expect(DictationConfig.default.model == CleanupProvider.applePrivateCloud.defaultModel)
        #expect(APIKeys().isReady(for: .default) == true)
        #expect(DictationLanguage.resolved(from: "en") == .english)
        #expect(DictationLanguage.resolved(from: "es") == .spanish)
        #expect(DictationLanguage.resolved(from: "es-MX") == .spanish)
        #expect(DictationLanguage.resolved(from: "fr") == .english)

        let workDict = CustomDictionary(
            name: "Work",
            entries: ["ARR": "Annual Recurring Revenue", "QBR": "Quarterly Business Review"],
            linkedStyles: [.work, .polishedEmail]
        )

        let custom = DictationConfig(
            transcriptionEngine: .appleSpeech,
            provider: .anthropic,
            model: "claude-sonnet-5-5",
            openAIServiceTier: .standard,
            reasoningEffort: .high,
            enablePromptCache: false,
            language: "es",
            vocabulary: ["Oso": "My dog", "Shamir": "My first name"],
            customDictionaries: [workDict],
            style: .work,
            voiceIsolation: false,
            hapticsEnabled: false,
            autoStartOnOpen: true,
            fallbackToAppleOnDeviceCleanup: true
        )

        store.saveConfig(custom)
        #expect(store.loadConfig() == custom)
    }

    @Test("Partial config JSON decodes with sensible defaults")
    func partialConfigDecode() throws {
        let partialJSON = Data(#"{"provider":"gemini","language":"fr"}"#.utf8)
        let decoded = try JSONDecoder().decode(DictationConfig.self, from: partialJSON)

        #expect(decoded.transcriptionEngine == .cohereNano)
        #expect(decoded.provider == .gemini)
        #expect(decoded.model == CleanupProvider.gemini.defaultModel)
        #expect(decoded.language == "fr")
        #expect(decoded.enablePromptCache == true)
        #expect(decoded.reasoningEffort == .low)
        #expect(decoded.saveHistory == true)
        #expect(decoded.autoStartOnOpen == false)
        #expect(decoded.fallbackToAppleOnDeviceCleanup == false)
        #expect(decoded.customDictionaries == [.defaultWork])
    }

    @Test("Style-linked dictionaries merge on top of General only for linked styles and preserve empty custom list")
    func styleLinkedDictionariesMergeAndPersist() throws {
        var config = DictationConfig.default
        config.vocabulary = [
            "Oso": "My dog",
            "PM": "Afternoon time",
        ]
        config.customDictionaries = [
            CustomDictionary(
                name: "Work",
                entries: [
                    "ARR": "Annual Recurring Revenue",
                    "PM": "Product Manager",
                ],
                linkedStyles: [.polishedEmail, .work]
            ),
            CustomDictionary(
                name: "Dev",
                entries: [
                    "gRPC": "RPC framework",
                ],
                linkedStyles: [.work]
            ),
        ]

        // Style normalization keeps canonical DictationStyle order.
        #expect(config.customDictionaries[0].linkedStyles == [.work, .polishedEmail])
        #expect(config.customDictionaries[0].linkedStylesSummary == "Work, Polished Email")

        // Unlinked style gets General only (no work jargon).
        let naturalVocab = config.effectiveVocabulary(for: .naturalClean)
        #expect(naturalVocab == ["Oso": "My dog", "PM": "Afternoon time"])

        // Work style merges General + Work + Dev, with Work overriding PM.
        let workVocab = config.effectiveVocabulary(for: .work)
        #expect(workVocab == [
            "Oso": "My dog",
            "PM": "Product Manager",
            "ARR": "Annual Recurring Revenue",
            "gRPC": "RPC framework",
        ])

        // Polished Email gets General + Work, without Dev.
        let emailVocab = config.effectiveVocabulary(for: .polishedEmail)
        #expect(emailVocab == [
            "Oso": "My dog",
            "PM": "Product Manager",
            "ARR": "Annual Recurring Revenue",
        ])

        #expect(config.linkedDictionaries(for: .work).map(\.name) == ["Work", "Dev"])
        #expect(config.linkedDictionaries(for: .veryCasual).isEmpty)
        #expect(config.totalVocabularyCount == 5)

        // Explicitly deleted customDictionaries ([]) stays empty after round-trip (does not resurrect defaultWork).
        let (store, suiteName) = makeIsolatedStore()
        defer { cleanupSuite(suiteName) }
        var emptyCustom = DictationConfig.default
        emptyCustom.customDictionaries = []
        store.saveConfig(emptyCustom)
        #expect(store.loadConfig().customDictionaries.isEmpty)

        // Direct mutation of linkedStyles normalizes order and removes duplicates via didSet.
        var dict = CustomDictionary(name: "Engineering", entries: ["API": "Interface"])
        dict.linkedStyles = [.veryCasual, .work, .veryCasual, .conciseChat]
        #expect(dict.linkedStyles == [.conciseChat, .work, .veryCasual])
    }

    @Test("Unknown enum rawValues in saved config or history preserve user data instead of failing decode")
    func resilientDecodingForUnknownEnumValues() throws {
        let configJSON = Data(#"""
        {
          "provider": "futureProvider",
          "style": "futureStyle",
          "reasoningEffort": "ultra",
          "openAIServiceTier": "turbo",
          "colorway": "titanium",
          "systemPrompt": "Legacy persisted prompt",
          "vocabulary": { "Oso": "My dog" },
          "customDictionaries": [
            {
              "name": "Custom",
              "entries": { "QBR": "Quarterly Business Review" },
              "linkedStyles": ["work", "removedStyle", "work"]
            }
          ]
        }
        """#.utf8)
        let decoded = try JSONDecoder().decode(DictationConfig.self, from: configJSON)
        #expect(decoded.provider == DictationConfig.default.provider)
        #expect(decoded.style == .naturalClean)
        #expect(decoded.vocabulary == ["Oso": "My dog"])
        #expect(decoded.customDictionaries.count == 1)
        #expect(decoded.customDictionaries[0].linkedStyles == [.work])

        let historyJSON = Data(#"""
        {
          "rawTranscript": "um test",
          "cleanedText": "Test.",
          "provider": "legacyRemovedProvider",
          "model": "old-model",
          "transcriptionMs": 120,
          "cleanupMs": 300
        }
        """#.utf8)
        let item = try JSONDecoder().decode(DictationHistoryItem.self, from: historyJSON)
        #expect(item.cleanedText == "Test.")
        #expect(item.provider == .applePrivateCloud)
        #expect(item.transcriptionEngine == nil)

        let unknownEngineJSON = Data(#"""
        {
          "rawTranscript": "um future",
          "cleanedText": "Future.",
          "transcriptionEngine": "futureModelV9",
          "provider": "applePrivateCloud",
          "model": "Apple Private Cloud",
          "transcriptionMs": 120,
          "cleanupMs": 300
        }
        """#.utf8)
        let futureItem = try JSONDecoder().decode(DictationHistoryItem.self, from: unknownEngineJSON)
        #expect(futureItem.transcriptionEngine == nil)
    }

    @Test("Legacy cloud STT engine rawValues migrate cleanly to Cohere Nano")
    func legacyCloudSTTMigration() throws {
        for legacy in ["groqWhisper", "openAITranscribe", "geminiTranscribe", "geminiNativeAudio"] {
            let json = Data(#"{"transcriptionEngine":"\#(legacy)","provider":"openAI","language":"en"}"#.utf8)
            let decoded = try JSONDecoder().decode(DictationConfig.self, from: json)
            #expect(decoded.transcriptionEngine == .cohereNano)
            #expect(decoded.provider == .openAI)
        }
    }

    @Test("History appends newest-first, loads, and clears")
    func historyRoundTrip() {
        let (store, suiteName) = makeIsolatedStore()
        defer { cleanupSuite(suiteName) }

        #expect(store.loadHistory().isEmpty)

        let first = DictationHistoryItem(
            rawTranscript: "um first",
            cleanedText: "First.",
            transcriptionEngine: .cohereNano,
            provider: .openAI,
            model: "gpt-6.2-sol",
            transcriptionMs: 420,
            cleanupMs: 850,
            cachedInputTokens: 1080
        )
        let second = DictationHistoryItem(
            rawTranscript: "uh second",
            cleanedText: "Second.",
            transcriptionEngine: .appleSpeech,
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
        #expect(loaded[0].transcriptionEngine == .appleSpeech)
        #expect(loaded[1] == first)
        #expect(loaded[1].transcriptionEngine == .cohereNano)

        store.deleteHistoryItem(id: second.id)
        let afterDelete = store.loadHistory()
        #expect(afterDelete.count == 1)
        #expect(afterDelete[0] == first)

        store.clearHistory()
        #expect(store.loadHistory().isEmpty)

        // Caps history at 100 items, keeping newest entries.
        for i in 1...105 {
            store.appendHistory(
                DictationHistoryItem(
                    rawTranscript: "raw \(i)",
                    cleanedText: "clean \(i)",
                    provider: .applePrivateCloud,
                    model: "apple-private-cloud",
                    transcriptionMs: 10,
                    cleanupMs: 20
                )
            )
        }
        let capped = store.loadHistory()
        #expect(capped.count == 100)
        #expect(capped.first?.cleanedText == "clean 105")
        #expect(capped.last?.cleanedText == "clean 6")
    }

    @Test("Held dictation saves, loads, overwrites, and clears")
    func heldDictationLifecycle() {
        let (store, suiteName) = makeIsolatedStore()
        defer { cleanupSuite(suiteName) }

        #expect(store.loadHeldDictation() == nil)

        let savedFirst = store.saveHeldDictation("Tell Sophie I am on my way.")
        let firstHeld = store.loadHeldDictation()
        #expect(firstHeld == savedFirst)
        #expect(firstHeld?.text == "Tell Sophie I am on my way.")

        let savedSecond = store.saveHeldDictation("Updated held dictation.")
        let secondHeld = store.loadHeldDictation()
        #expect(secondHeld == savedSecond)
        #expect(secondHeld?.text == "Updated held dictation.")
        #expect(secondHeld?.id != firstHeld?.id)

        store.clearHeldDictation()
        #expect(store.loadHeldDictation() == nil)
    }

    @Test("APIKeys resolves 1-key cleanup readiness per provider")
    func apiKeysReadiness() {
        let keys = APIKeys(openAI: "sk_oa", anthropic: "   ", gemini: "AIza_gm")

        #expect(keys.cleanupKey(for: .openAI) == "sk_oa")
        #expect(keys.cleanupKey(for: .anthropic) == "   ")
        #expect(keys.cleanupKey(for: .gemini) == "AIza_gm")

        #expect(keys.isReady(for: .openAI) == true)
        #expect(keys.isReady(for: .anthropic) == false)
        #expect(keys.isReady(for: .gemini) == true)
        #expect(APIKeys().isReady(for: .applePrivateCloud) == true)
        #expect(APIKeys().isReady(for: .appleIntelligence) == true)

        var openAIConfig = DictationConfig.default
        openAIConfig.provider = .openAI
        #expect(keys.isReady(for: openAIConfig) == true)
        #expect(keys.missingKeyDescription(for: openAIConfig) == nil)

        var anthropicConfig = DictationConfig.default
        anthropicConfig.provider = .anthropic
        #expect(keys.isReady(for: anthropicConfig) == false)
        #expect(keys.missingKeyDescription(for: anthropicConfig) == "Anthropic")
    }
}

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
        #expect(DictationLanguage.resolved(from: "auto") == .auto)
        #expect(DictationLanguage.resolved(from: "AUTO") == .auto)
        #expect(DictationLanguage.resolved(from: "en") == .english)
        #expect(DictationLanguage.resolved(from: "es") == .spanish)
        #expect(DictationLanguage.resolved(from: "es-MX") == .spanish)
        #expect(DictationLanguage.resolved(from: "fr") == .english)
        #expect(DictationLanguage.auto.shortLabel == "Auto")
        #expect(DictationLanguage.english.shortLabel == "EN")
        #expect(DictationLanguage.spanish.shortLabel == "ES")
        #expect(CohereNanoModelStore.tokenID(for: DictationLanguage.auto.rawValue) == CohereNanoModelStore.autoLanguageTokenID)

        let workDict = CustomDictionary(
            name: "Work",
            entries: ["ARR": "Annual Recurring Revenue", "QBR": "Quarterly Business Review"],
            linkedStyles: [.conciseChat, .polishedEmail]
        )

        let custom = DictationConfig(
            transcriptionEngine: .cohereNano,
            provider: .localCleanup,
            language: "es",
            vocabulary: ["Oso": "My dog", "Shamir": "My first name"],
            customDictionaries: [workDict],
            style: .polishedEmail,
            hapticsEnabled: false,
            autoStartOnOpen: true,
            fallbackToAppleOnDeviceCleanup: true
        )

        store.saveConfig(custom)
        #expect(store.loadConfig() == custom)
    }

    @Test("Partial and legacy BYOK config JSON migrates cleanly to Apple Private Cloud")
    func partialConfigDecode() throws {
        let legacyBYOKJSON = Data(#"{"provider":"gemini","model":"gemini-4-hydrogen","reasoningEffort":"high","openAIServiceTier":"fast","enablePromptCache":false,"voiceIsolation":true,"language":"es"}"#.utf8)
        let decoded = try JSONDecoder().decode(DictationConfig.self, from: legacyBYOKJSON)

        #expect(decoded.transcriptionEngine == .cohereNano)
        #expect(decoded.provider == .applePrivateCloud)
        #expect(decoded.language == "es")
        #expect(decoded.saveHistory == true)
        #expect(decoded.autoStartOnOpen == false)
        #expect(decoded.fallbackToAppleOnDeviceCleanup == false)
        #expect(decoded.customDictionaries == [.defaultWork])
    }

    @Test("The four writing styles keep their saved identifiers and Work remains a dictionary")
    func writingStylePresets() {
        #expect(DictationStyle.allCases.map(\.displayName) == ["Natural", "Concise", "Polished", "very casual"])
        #expect(DictationStyle.allCases.map(\.rawValue) == ["naturalClean", "conciseChat", "polishedEmail", "veryCasual"])
        #expect(DictationConfig.default.style == .naturalClean)
        #expect(CustomDictionary.defaultWork.name == "Work")
        #expect(CustomDictionary.defaultWork.linkedStyles == [.polishedEmail])
    }

    @Test("Saved Work selections and dictionary links migrate together to Polished")
    func legacyWorkStyleMigration() throws {
        let legacy = Data(#"""
        {
          "style": "work",
          "customDictionaries": [
            {"name": "Work", "entries": {"QBR": "Quarterly review"}, "linkedStyles": ["work"]},
            {"name": "Clients", "linkedStyles": ["work", "conciseChat", "polishedEmail"]}
          ]
        }
        """#.utf8)
        let config = try JSONDecoder().decode(DictationConfig.self, from: legacy)
        #expect(config.style == .polishedEmail)
        #expect(config.effectiveVocabulary["QBR"] == "Quarterly review")
        #expect(config.effectiveVocabulary(for: .conciseChat)["QBR"] == nil)
        #expect(config.customDictionaries.map(\.linkedStyles) == [[.polishedEmail], [.conciseChat, .polishedEmail]])

        let saved = try JSONEncoder().encode(config)
        #expect(!String(decoding: saved, as: UTF8.self).contains(#""work""#))
        #expect(try JSONDecoder().decode(DictationConfig.self, from: saved) == config)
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
                linkedStyles: [.polishedEmail, .conciseChat]
            ),
            CustomDictionary(
                name: "Dev",
                entries: [
                    "gRPC": "RPC framework",
                ],
                linkedStyles: [.conciseChat]
            ),
        ]

        // Style normalization keeps canonical DictationStyle order.
        #expect(config.customDictionaries[0].linkedStyles == [.conciseChat, .polishedEmail])
        #expect(config.customDictionaries[0].linkedStylesSummary == "Concise, Polished")

        // Unlinked style gets General only (no work jargon).
        let naturalVocab = config.effectiveVocabulary(for: .naturalClean)
        #expect(naturalVocab == ["Oso": "My dog", "PM": "Afternoon time"])

        // Concise merges General + Work + Dev, with Work overriding PM.
        let conciseVocab = config.effectiveVocabulary(for: .conciseChat)
        #expect(conciseVocab == [
            "Oso": "My dog",
            "PM": "Product Manager",
            "ARR": "Annual Recurring Revenue",
            "gRPC": "RPC framework",
        ])

        // Polished gets General + Work, without Dev.
        let polishedVocab = config.effectiveVocabulary(for: .polishedEmail)
        #expect(polishedVocab == [
            "Oso": "My dog",
            "PM": "Product Manager",
            "ARR": "Annual Recurring Revenue",
        ])

        #expect(config.linkedDictionaries(for: .conciseChat).map(\.name) == ["Work", "Dev"])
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
        dict.linkedStyles = [.veryCasual, .polishedEmail, .veryCasual, .conciseChat]
        #expect(dict.linkedStyles == [.conciseChat, .polishedEmail, .veryCasual])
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
        #expect(decoded.customDictionaries[0].linkedStyles == [.polishedEmail])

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
        #expect(futureItem.fallbackReason == nil)
        #expect(futureItem.fallbackDetail == nil)
        #expect(futureItem.attemptedCloudMs == nil)

        let unknownFallbackJSON = Data(#"""
        {
          "rawTranscript": "um fallback",
          "cleanedText": "um fallback",
          "transcriptionEngine": "cohereNano",
          "provider": "applePrivateCloud",
          "model": "Raw (On-Device)",
          "transcriptionMs": 180,
          "cleanupMs": 0,
          "fallbackReason": "futureReasonV9",
          "fallbackDetail": "   ",
          "attemptedCloudMs": 3005
        }
        """#.utf8)
        let unknownFallbackItem = try JSONDecoder().decode(DictationHistoryItem.self, from: unknownFallbackJSON)
        #expect(unknownFallbackItem.fallbackReason == nil)
        #expect(unknownFallbackItem.fallbackDetail == nil)
        #expect(unknownFallbackItem.attemptedCloudMs == 3005)
    }

    @Test("Legacy cloud STT and BYOK provider rawValues migrate cleanly to Cohere Nano and Apple Private Cloud")
    func legacyCloudSTTMigration() throws {
        for legacySTT in ["groqWhisper", "openAITranscribe", "geminiTranscribe", "geminiNativeAudio"] {
            for legacyProvider in ["openAI", "anthropic", "gemini"] {
                let json = Data(#"{"transcriptionEngine":"\#(legacySTT)","provider":"\#(legacyProvider)","language":"en"}"#.utf8)
                let decoded = try JSONDecoder().decode(DictationConfig.self, from: json)
                #expect(decoded.transcriptionEngine == .cohereNano)
                #expect(decoded.provider == .applePrivateCloud)
            }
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
            provider: .applePrivateCloud,
            model: "Apple Private Cloud",
            transcriptionMs: 420,
            cleanupMs: 850,
            cachedInputTokens: 1080
        )
        let second = DictationHistoryItem(
            rawTranscript: "uh second",
            cleanedText: "Second.",
            transcriptionEngine: .cohereNano,
            provider: .localCleanup,
            model: "Clear Local (Fallback)",
            transcriptionMs: 390,
            cleanupMs: 1120,
            cachedInputTokens: nil,
            fallbackReason: .timeout,
            fallbackDetail: "Private Cloud timed out waiting for first token.",
            attemptedCloudMs: 3012
        )

        store.appendHistory(first)
        store.appendHistory(second)

        let loaded = store.loadHistory()
        #expect(loaded.count == 2)
        #expect(loaded[0] == second)
        #expect(loaded[0].transcriptionEngine == .cohereNano)
        #expect(loaded[0].fallbackReason == .timeout)
        #expect(loaded[0].fallbackDetail == "Private Cloud timed out waiting for first token.")
        #expect(loaded[0].attemptedCloudMs == 3012)
        #expect(loaded[1] == first)
        #expect(loaded[1].transcriptionEngine == .cohereNano)
        #expect(loaded[1].fallbackReason == nil)
        #expect(loaded[1].fallbackDetail == nil)
        #expect(loaded[1].attemptedCloudMs == nil)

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

    @Test("Lossy array decoding preserves valid history entries alongside a corrupt entry, and keyboard Full Access verification persists")
    func lossyDecodingAndKeyboardVerification() throws {
        let (store, suiteName) = makeIsolatedStore()
        defer { cleanupSuite(suiteName) }

        #expect(store.hasVerifiedKeyboardFullAccess() == false)
        store.recordKeyboardFullAccessVerified()
        #expect(store.hasVerifiedKeyboardFullAccess() == true)

        // Inject raw history array containing 2 valid items + 1 corrupt non-object element.
        let valid1 = DictationHistoryItem(
            rawTranscript: "first raw",
            cleanedText: "First clean.",
            provider: .applePrivateCloud,
            model: "Apple Private Cloud",
            transcriptionMs: 50,
            cleanupMs: 80
        )
        let valid2 = DictationHistoryItem(
            rawTranscript: "second raw",
            cleanedText: "Second clean.",
            provider: .off,
            model: "Off",
            transcriptionMs: 40,
            cleanupMs: 0
        )
        let encoder = JSONEncoder()
        let obj1 = try String(decoding: encoder.encode(valid1), as: UTF8.self)
        let obj2 = try String(decoding: encoder.encode(valid2), as: UTF8.self)
        let mixedJSON = Data("[\(obj1), null, \"corrupt-entry\", \(obj2), null]".utf8)
        UserDefaults(suiteName: suiteName)?.set(mixedJSON, forKey: "clearDictation.history.v1")

        let recovered = store.loadHistory()
        #expect(recovered.count == 2)
        #expect(recovered[0].cleanedText == "First clean.")
        #expect(recovered[1].cleanedText == "Second clean.")

        // JSON null elements inside customDictionaries/snippets must decode without hanging.
        let nullArrayConfig = Data(
            """
            {
              "customDictionaries": [null, {"name": "Eng", "entries": {"Swift": "lang"}, "linkedStyles": ["work"]}, null],
              "snippets": [null, {"trigger": "sig", "expansion": "Best,\\nShamir"}, null]
            }
            """.utf8
        )
        UserDefaults(suiteName: suiteName)?.set(nullArrayConfig, forKey: "clearDictation.config.v1")
        let loadedNullSafe = store.loadConfig()
        #expect(loadedNullSafe.customDictionaries.count == 1)
        #expect(loadedNullSafe.customDictionaries.first?.name == "Eng")
        #expect(loadedNullSafe.snippets.count == 1)
        #expect(loadedNullSafe.snippets.first?.trigger == "sig")

        // Corrupt top-level config JSON backs up original bytes before returning default.
        let corruptConfig = Data("{not valid json".utf8)
        UserDefaults(suiteName: suiteName)?.set(corruptConfig, forKey: "clearDictation.config.v1")
        #expect(store.loadConfig() == .default)
        #expect(UserDefaults(suiteName: suiteName)?.data(forKey: "clearDictation.config.v1.corruptBackup") == corruptConfig)
    }

    @Test("Restoring a deleted history item preserves reverse-chronological order without duplicates")
    func restoreHistoryItemOrdering() {
        let (store, suiteName) = makeIsolatedStore()
        defer { cleanupSuite(suiteName) }

        let now = Date()
        let oldest = DictationHistoryItem(
            createdAt: now.addingTimeInterval(-120),
            rawTranscript: "oldest",
            cleanedText: "Oldest.",
            provider: .applePrivateCloud,
            model: "Apple Private Cloud",
            transcriptionMs: 10,
            cleanupMs: 20
        )
        let middle = DictationHistoryItem(
            createdAt: now.addingTimeInterval(-60),
            rawTranscript: "middle",
            cleanedText: "Middle.",
            provider: .applePrivateCloud,
            model: "Apple Private Cloud",
            transcriptionMs: 10,
            cleanupMs: 20
        )
        let newest = DictationHistoryItem(
            createdAt: now,
            rawTranscript: "newest",
            cleanedText: "Newest.",
            provider: .applePrivateCloud,
            model: "Apple Private Cloud",
            transcriptionMs: 10,
            cleanupMs: 20
        )

        store.appendHistory(oldest)
        store.appendHistory(middle)
        store.appendHistory(newest)

        store.deleteHistoryItem(id: middle.id)
        #expect(store.loadHistory().map(\.id) == [newest.id, oldest.id])

        store.restoreHistoryItem(middle)
        #expect(store.loadHistory().map(\.id) == [newest.id, middle.id, oldest.id])

        // Re-restoring an already present item does not duplicate it.
        store.restoreHistoryItem(middle)
        #expect(store.loadHistory().map(\.id) == [newest.id, middle.id, oldest.id])
    }

    @Test("ChatGPT and API-key providers round-trip cleanly while legacy openAI migrates to Apple Private Cloud")
    func openAIProvidersRoundTrip() throws {
        let (store, suiteName) = makeIsolatedStore()
        defer { cleanupSuite(suiteName) }

        for provider in [CleanupProvider.chatGPT, .openAIFast, .openAIAudio] {
            var cfg = DictationConfig.default
            cfg.provider = provider
            store.saveConfig(cfg)
            let loaded = store.loadConfig()
            #expect(loaded.provider == provider)
            #expect(loaded.provider.isOpenAI == true)
            #expect(loaded.provider.requiresOpenAIAPIKey == (provider != .chatGPT))
            #expect(loaded.provider.usesDirectAudio == (provider == .openAIAudio))
        }

        let legacy = Data(#"{"provider":"openAI"}"#.utf8)
        let decoded = try JSONDecoder().decode(DictationConfig.self, from: legacy)
        #expect(decoded.provider == .applePrivateCloud)
    }

    @Test("Fresh installs default to Apple Speech on < 8 GB iPhones and Cohere Nano on 8 GB+ devices while preserving saved Apple choices")
    func freshInstallEngineDefaultByDeviceEligibilityAndUpgradePreservation() throws {
        // Existing users who chose Apple Speech + Apple On-Device keep their exact offline choices across upgrades.
        let savedAppleJSON = Data(#"{"transcriptionEngine":"appleSpeech","provider":"appleIntelligence","lastActiveProvider":"appleIntelligence"}"#.utf8)
        let decoded = try JSONDecoder().decode(DictationConfig.self, from: savedAppleJSON)
        #expect(decoded.transcriptionEngine == .appleSpeech)
        #expect(decoded.provider == .appleIntelligence)
        #expect(decoded.lastActiveProvider == .appleIntelligence)

        let ineligibleSuite = "wehbellc.ClearDictation.tests.\(UUID().uuidString)"
        let eligibleSuite = "wehbellc.ClearDictation.tests.\(UUID().uuidString)"
        defer {
            cleanupSuite(ineligibleSuite)
            cleanupSuite(eligibleSuite)
        }

        let ineligibleStore = DictationSettingsStore(suiteName: ineligibleSuite, isCohereNanoEligible: false)
        let eligibleStore = DictationSettingsStore(suiteName: eligibleSuite, isCohereNanoEligible: true)

        #expect(ineligibleStore.loadConfig().transcriptionEngine == .appleSpeech)
        #expect(eligibleStore.loadConfig().transcriptionEngine == .cohereNano)

        // Corrupt config on a < 8 GB device also falls back cleanly to Apple Speech.
        UserDefaults(suiteName: ineligibleSuite)?.set(Data("{corrupt".utf8), forKey: "clearDictation.config.v1")
        #expect(ineligibleStore.loadConfig().transcriptionEngine == .appleSpeech)

        // Explicitly saved config still preserves the user's chosen engine verbatim.
        var explicit = DictationConfig.default
        explicit.transcriptionEngine = .cohereNano
        ineligibleStore.saveConfig(explicit)
        #expect(ineligibleStore.loadConfig().transcriptionEngine == .cohereNano)
    }

    @Test("Cleanup toggle remembers last active provider across persistence and legacy decode")
    func cleanupToggleRemembersLastActiveProvider() throws {
        let (store, suiteName) = makeIsolatedStore()
        defer { cleanupSuite(suiteName) }

        for activeProvider in [
            CleanupProvider.applePrivateCloud,
            .localCleanup,
            .appleIntelligence,
            .chatGPT,
            .openAIFast,
            .openAIAudio,
        ] {
            var cfg = DictationConfig.default
            cfg.provider = activeProvider
            #expect(cfg.isCleanupEnabled == true)
            #expect(cfg.lastActiveProvider == activeProvider)

            cfg.setCleanupEnabled(false)
            #expect(cfg.provider == .off)
            #expect(cfg.isCleanupEnabled == false)
            #expect(cfg.lastActiveProvider == activeProvider)

            store.saveConfig(cfg)
            var loaded = store.loadConfig()
            #expect(loaded.provider == .off)
            #expect(loaded.lastActiveProvider == activeProvider)

            loaded.setCleanupEnabled(true)
            #expect(loaded.provider == activeProvider)
            #expect(loaded.isCleanupEnabled == true)
            #expect(loaded.lastActiveProvider == activeProvider)
        }

        // Legacy v1.0.0 JSON with provider="off" and no lastActiveProvider defaults restoration to Apple Private Cloud.
        let legacyOffJSON = Data(#"{"provider":"off","style":"polishedEmail"}"#.utf8)
        var decodedOff = try JSONDecoder().decode(DictationConfig.self, from: legacyOffJSON)
        #expect(decodedOff.provider == .off)
        #expect(decodedOff.lastActiveProvider == .applePrivateCloud)
        decodedOff.setCleanupEnabled(true)
        #expect(decodedOff.provider == .applePrivateCloud)

        // Legacy JSON with an active provider seeds lastActiveProvider from provider.
        let legacyOpenAIJSON = Data(#"{"provider":"openAIFast"}"#.utf8)
        let decodedOpenAI = try JSONDecoder().decode(DictationConfig.self, from: legacyOpenAIJSON)
        #expect(decodedOpenAI.provider == .openAIFast)
        #expect(decodedOpenAI.lastActiveProvider == .openAIFast)

        // lastActiveProvider can never remain .off.
        var normalized = DictationConfig(provider: .off, lastActiveProvider: .off)
        #expect(normalized.lastActiveProvider == .applePrivateCloud)
        normalized.lastActiveProvider = .off
        #expect(normalized.lastActiveProvider == .applePrivateCloud)
    }
}

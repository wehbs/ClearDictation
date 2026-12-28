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

        #expect(store.loadConfig() == DeviceHardwareProfile.current().recommendedFreshInstallConfig())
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
        #expect(DictationConfig.default.numbersAsDigits == false)
        #expect(DictationConfig.default.useBulletPoints == false)
        #expect(DictationConfig.default.customInstructionsEnabled == false)
        #expect(DictationConfig.default.hasActiveCustomInstructions == false)
        #expect(DictationStyle.veryCasual.instruction?.contains("write every letter in lowercase") == true)
        #expect(CustomDictionary.defaultWork.name == "Work")
        #expect(CustomDictionary.defaultWork.linkedStyles == [.polishedEmail])
    }

    @Test("Formatting toggles and Custom Instructions toggle migrate, persist, and compose across all cleaners")
    func formattingTogglesAndCustomInstructionsMigration() throws {
        // 1. Legacy saved config with non-empty customInstructions auto-migrates enabled = true once.
        let legacyNonEmpty = Data(#"{"customInstructions":"Use British spelling."}"#.utf8)
        let migrated = try JSONDecoder().decode(DictationConfig.self, from: legacyNonEmpty)
        #expect(migrated.numbersAsDigits == false)
        #expect(migrated.useBulletPoints == false)
        #expect(migrated.customInstructionsEnabled == true)
        #expect(migrated.customInstructions == "Use British spelling.")
        #expect(migrated.hasActiveCustomInstructions == true)
        #expect(migrated.effectiveCustomInstructions == "Use British spelling.")

        // 2. Legacy saved config with whitespace-only customInstructions stays disabled.
        let legacyWhitespace = Data(#"{"customInstructions":"   \n  "}"#.utf8)
        let migratedEmpty = try JSONDecoder().decode(DictationConfig.self, from: legacyWhitespace)
        #expect(migratedEmpty.customInstructionsEnabled == false)
        #expect(migratedEmpty.hasActiveCustomInstructions == false)

        // 3. Explicit Off preserves saved text while suppressing prompt injection.
        var disabledWithText = migrated
        disabledWithText.numbersAsDigits = true
        disabledWithText.useBulletPoints = true
        disabledWithText.customInstructionsEnabled = false
        let encoded = try JSONEncoder().encode(disabledWithText)
        let roundTripped = try JSONDecoder().decode(DictationConfig.self, from: encoded)
        #expect(roundTripped.numbersAsDigits == true)
        #expect(roundTripped.useBulletPoints == true)
        #expect(roundTripped.customInstructionsEnabled == false)
        #expect(roundTripped.customInstructions == "Use British spelling.")
        #expect(roundTripped.hasActiveCustomInstructions == false)
        #expect(roundTripped.effectiveCustomInstructions.isEmpty)

        // 4. Enabled toggle with empty/whitespace text still reports hasActiveCustomInstructions == false.
        var enabledEmpty = DictationConfig.default
        enabledEmpty.customInstructionsEnabled = true
        enabledEmpty.customInstructions = "   "
        #expect(enabledEmpty.hasActiveCustomInstructions == false)
        #expect(enabledEmpty.effectiveCustomInstructions.isEmpty)

        // 5. Formatting toggles inject across PCC, Apple On-Device, OpenAI, and Local Cleanup even when Custom Instructions is Off.
        let pcc = ApplePrivateCloudCleaner.buildInstructions(config: roundTripped)
        #expect(pcc.contains(ClearDictationConstants.numbersAsDigitsInstruction))
        #expect(pcc.contains(ClearDictationConstants.useBulletPointsInstruction))
        #expect(!pcc.contains("Use British spelling."))

        let onDevice = AppleOnDeviceCleaner.buildInstructions(config: roundTripped)
        #expect(onDevice.contains("STYLE:"))
        #expect(onDevice.contains(ClearDictationConstants.numbersAsDigitsInstruction))
        #expect(onDevice.contains(ClearDictationConstants.useBulletPointsInstruction))
        #expect(!onDevice.contains("Use British spelling."))

        let openAI = OpenAIResponsesClient.buildDeveloperPrompt(config: roundTripped)
        #expect(openAI.contains(ClearDictationConstants.numbersAsDigitsInstruction))
        #expect(openAI.contains(ClearDictationConstants.useBulletPointsInstruction))
        #expect(!openAI.contains("Use British spelling."))

        let localPayload = LocalCleanupPromptBuilder.formatUserPayload(
            transcript: "first buy three apples second buy five pears",
            config: roundTripped
        )
        #expect(localPayload.contains("<custom>"))
        #expect(localPayload.contains(LocalCleanupPromptBuilder.numbersAsDigitsInstruction))
        #expect(localPayload.contains(ClearDictationConstants.useBulletPointsInstruction))
        #expect(!localPayload.contains("Use British spelling."))

        // 6. Enabling Custom Instructions appends the saved free-text alongside the active formatting toggles.
        var bothActive = roundTripped
        bothActive.customInstructionsEnabled = true
        #expect(bothActive.hasActiveCustomInstructions == true)
        let localWithBoth = LocalCleanupPromptBuilder.formatUserPayload(
            transcript: "first buy three apples",
            config: bothActive
        )
        #expect(localWithBoth.contains(LocalCleanupPromptBuilder.numbersAsDigitsInstruction))
        #expect(localWithBoth.contains(ClearDictationConstants.useBulletPointsInstruction))
        #expect(localWithBoth.contains("Use British spelling."))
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

        // Corrupt top-level config JSON backs up original bytes before returning fresh-install default.
        let corruptConfig = Data("{not valid json".utf8)
        UserDefaults(suiteName: suiteName)?.set(corruptConfig, forKey: "clearDictation.config.v1")
        #expect(store.loadConfig() == DeviceHardwareProfile.current().recommendedFreshInstallConfig())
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

    @Test("ChatGPT and OpenAI Fast round-trip cleanly while removed audio providers migrate safely")
    func openAIProvidersRoundTrip() throws {
        let (store, suiteName) = makeIsolatedStore()
        defer { cleanupSuite(suiteName) }

        for provider in [CleanupProvider.chatGPT, .openAIFast] {
            var cfg = DictationConfig.default
            cfg.provider = provider
            store.saveConfig(cfg)
            let loaded = store.loadConfig()
            #expect(loaded.provider == provider)
            #expect(loaded.provider.isOpenAI == true)
            #expect(loaded.provider.requiresOpenAIAPIKey == (provider != .chatGPT))
        }

        let legacy = Data(#"{"provider":"openAI"}"#.utf8)
        let decoded = try JSONDecoder().decode(DictationConfig.self, from: legacy)
        #expect(decoded.provider == .applePrivateCloud)

        // Removed `openAIAudio` migrates cleanly to `openAIFast` (preserving the user's OpenAI API key workflow).
        let legacyOpenAIAudio = Data(#"{"provider":"openAIAudio","lastActiveProvider":"openAIAudio"}"#.utf8)
        let decodedOpenAIAudio = try JSONDecoder().decode(DictationConfig.self, from: legacyOpenAIAudio)
        #expect(decodedOpenAIAudio.provider == .openAIFast)
        #expect(decodedOpenAIAudio.lastActiveProvider == .openAIFast)

        let legacyOffWithOpenAIAudio = Data(#"{"provider":"off","lastActiveProvider":"openAIAudio"}"#.utf8)
        let decodedOffOpenAIAudio = try JSONDecoder().decode(DictationConfig.self, from: legacyOffWithOpenAIAudio)
        #expect(decodedOffOpenAIAudio.provider == .off)
        #expect(decodedOffOpenAIAudio.lastActiveProvider == .openAIFast)

        // Removed `geminiAudio` migrates to Apple Private Cloud on eligible devices, and safely to Off on < 8 GB iPhones.
        let legacyGeminiAudio = Data(#"{"provider":"geminiAudio","lastActiveProvider":"geminiAudio"}"#.utf8)
        let decodedGeminiAudio = try JSONDecoder().decode(DictationConfig.self, from: legacyGeminiAudio)
        #expect(decodedGeminiAudio.provider == .applePrivateCloud)

        let ineligibleSuite = "wehbellc.ClearDictation.tests.\(UUID().uuidString)"
        let eligibleSuite = "wehbellc.ClearDictation.tests.\(UUID().uuidString)"
        let nonAI8GBSuite = "wehbellc.ClearDictation.tests.\(UUID().uuidString)"
        defer {
            cleanupSuite(ineligibleSuite)
            cleanupSuite(eligibleSuite)
            cleanupSuite(nonAI8GBSuite)
        }
        let ineligibleStore = DictationSettingsStore(suiteName: ineligibleSuite, isCohereNanoEligible: false)
        let eligibleStore = DictationSettingsStore(suiteName: eligibleSuite, isCohereNanoEligible: true)

        // < 8 GB upgraders from `geminiAudio` or `openAIAudio` also migrate off unsupported `.cohereNano` onto `.appleSpeech`.
        UserDefaults(suiteName: ineligibleSuite)?.set(legacyGeminiAudio, forKey: "clearDictation.config.v1")
        let migratedIneligibleGemini = ineligibleStore.loadConfig()
        #expect(migratedIneligibleGemini.provider == .off)
        #expect(migratedIneligibleGemini.transcriptionEngine == .appleSpeech)

        UserDefaults(suiteName: ineligibleSuite)?.set(legacyOpenAIAudio, forKey: "clearDictation.config.v1")
        let migratedIneligibleOpenAI = ineligibleStore.loadConfig()
        #expect(migratedIneligibleOpenAI.provider == .openAIFast)
        #expect(migratedIneligibleOpenAI.transcriptionEngine == .appleSpeech)

        let legacyOffGeminiAudio = Data(#"{"provider":"off","lastActiveProvider":"geminiAudio"}"#.utf8)
        UserDefaults(suiteName: ineligibleSuite)?.set(legacyOffGeminiAudio, forKey: "clearDictation.config.v1")
        let migratedIneligibleOff = ineligibleStore.loadConfig()
        let ineligibleProfile = DeviceHardwareProfile(
            physicalMemory: 6_000_000_000,
            supportsApple9NeuralEngine: false,
            isAppleIntelligenceHardwareEligible: false
        )
        #expect(migratedIneligibleOff.provider == .off)
        #expect(migratedIneligibleOff.transcriptionEngine == .appleSpeech)
        #expect(migratedIneligibleOff.displayActiveProvider(for: ineligibleProfile) == nil)

        // 8 GB+ Apple Intelligence–eligible device keeps Apple Private Cloud for `geminiAudio`.
        UserDefaults(suiteName: eligibleSuite)?.set(legacyGeminiAudio, forKey: "clearDictation.config.v1")
        #expect(eligibleStore.loadConfig().provider == .applePrivateCloud)
        #expect(eligibleStore.loadConfig().transcriptionEngine == .cohereNano)

        // 8 GB+ non-Apple-Intelligence device respects language when migrating `geminiAudio` and `lastActiveProvider`.
        let nonAI8GBProfile = DeviceHardwareProfile(
            physicalMemory: 8_000_000_000,
            supportsApple9NeuralEngine: true,
            isAppleIntelligenceHardwareEligible: false,
            freeDiskSpaceBytes: 10_000_000_000,
            preferredLanguages: ["en-US"]
        )
        let nonAI8GBStore = DictationSettingsStore(
            suiteName: nonAI8GBSuite,
            hardwareProfile: nonAI8GBProfile,
            isCohereNanoInstalled: true,
            isClearLocalInstalled: true
        )

        let legacyGeminiAuto = Data(#"{"provider":"geminiAudio","language":"auto"}"#.utf8)
        UserDefaults(suiteName: nonAI8GBSuite)?.set(legacyGeminiAuto, forKey: "clearDictation.config.v1")
        let migratedNonAIAuto = nonAI8GBStore.loadConfig()
        #expect(migratedNonAIAuto.provider == .localCleanup)
        #expect(migratedNonAIAuto.language == "en")
        #expect(migratedNonAIAuto.rememberedAutoLanguage == true)

        let legacyGeminiSpanish = Data(#"{"provider":"geminiAudio","language":"es"}"#.utf8)
        UserDefaults(suiteName: nonAI8GBSuite)?.set(legacyGeminiSpanish, forKey: "clearDictation.config.v1")
        let migratedNonAISpanish = nonAI8GBStore.loadConfig()
        #expect(migratedNonAISpanish.provider == .off)
        #expect(migratedNonAISpanish.language == "es")

        UserDefaults(suiteName: nonAI8GBSuite)?.set(legacyOffGeminiAudio, forKey: "clearDictation.config.v1")
        let migratedNonAIOff = nonAI8GBStore.loadConfig()
        #expect(migratedNonAIOff.provider == .off)
        #expect(migratedNonAIOff.lastActiveProvider == .localCleanup)
        #expect(migratedNonAIOff.displayActiveProvider(for: nonAI8GBProfile) == .localCleanup)

        // Low-disk 8 GB+ non-AI device without Clear Local installed falls back to `.off` instead of forcing a 1.4 GB download.
        let lowDiskNonAIProfile = DeviceHardwareProfile(
            physicalMemory: 8_000_000_000,
            supportsApple9NeuralEngine: true,
            isAppleIntelligenceHardwareEligible: false,
            freeDiskSpaceBytes: 500_000_000,
            preferredLanguages: ["en-US"]
        )
        let lowDiskNonAIStore = DictationSettingsStore(
            suiteName: nonAI8GBSuite,
            hardwareProfile: lowDiskNonAIProfile,
            isCohereNanoInstalled: false,
            isClearLocalInstalled: false
        )
        UserDefaults(suiteName: nonAI8GBSuite)?.set(legacyGeminiAudio, forKey: "clearDictation.config.v1")
        #expect(lowDiskNonAIStore.loadConfig().provider == .off)

        // Historical DictationHistoryItem entries from removed audio providers decode cleanly without being dropped.
        let historicalJSON = Data(
            """
            [
              {
                "id": "11111111-1111-1111-1111-111111111111",
                "createdAt": 0,
                "rawTranscript": "OpenAI audio note.",
                "cleanedText": "OpenAI audio note.",
                "provider": "openAIAudio",
                "model": "OpenAI Audio (gpt-6.3-astra)",
                "transcriptionMs": 0,
                "cleanupMs": 920
              },
              {
                "id": "22222222-2222-2222-2222-222222222222",
                "createdAt": 1,
                "rawTranscript": "Gemini audio note.",
                "cleanedText": "Gemini audio note.",
                "provider": "geminiAudio",
                "model": "Gemini Audio (gemini-helium)",
                "transcriptionMs": 0,
                "cleanupMs": 1480
              }
            ]
            """.utf8
        )
        UserDefaults(suiteName: suiteName)?.set(historicalJSON, forKey: "clearDictation.history.v1")
        let recoveredHistory = store.loadHistory()
        #expect(recoveredHistory.count == 2)
        #expect(recoveredHistory[0].model == "OpenAI Audio (gpt-6.3-astra)")
        #expect(recoveredHistory[0].provider == .openAIFast)
        #expect(recoveredHistory[1].model == "Gemini Audio (gemini-helium)")
        #expect(recoveredHistory[1].provider == .applePrivateCloud)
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
        #expect(ineligibleStore.loadConfig().provider == .off)
        #expect(eligibleStore.loadConfig().transcriptionEngine == .cohereNano)
        #expect(eligibleStore.loadConfig().provider == .localCleanup)

        // Corrupt config on a < 8 GB device also falls back cleanly to Apple Speech + Cleanup Off.
        UserDefaults(suiteName: ineligibleSuite)?.set(Data("{corrupt".utf8), forKey: "clearDictation.config.v1")
        #expect(ineligibleStore.loadConfig().transcriptionEngine == .appleSpeech)
        #expect(ineligibleStore.loadConfig().provider == .off)

        // Explicitly saved config still preserves the user's chosen engine verbatim.
        var explicit = DictationConfig.default
        explicit.transcriptionEngine = .cohereNano
        ineligibleStore.saveConfig(explicit)
        #expect(ineligibleStore.loadConfig().transcriptionEngine == .cohereNano)
    }

    @Test("DeviceHardwareProfile selects hardware-aware defaults, recommendations, unavailable reasons, and safe storage/language fallbacks")
    func hardwareProfileDefaultsAndRecommendations() {
        let iphone17ProEN = DeviceHardwareProfile(
            physicalMemory: 12_000_000_000,
            supportsApple9NeuralEngine: true,
            isAppleIntelligenceHardwareEligible: true,
            freeDiskSpaceBytes: 20_000_000_000,
            preferredLanguages: ["en-US"]
        )
        let cfg12EN = iphone17ProEN.recommendedFreshInstallConfig()
        #expect(cfg12EN.transcriptionEngine == .cohereNano)
        #expect(cfg12EN.provider == .localCleanup)
        #expect(cfg12EN.language == "en")
        #expect(iphone17ProEN.recommendedSpeechEngine == .cohereNano)
        #expect(iphone17ProEN.recommendedCleanupProvider(for: .english) == .localCleanup)
        #expect(iphone17ProEN.recommendedCleanupProvider(for: .spanish) == .applePrivateCloud)
        #expect(iphone17ProEN.recommendedCleanupProvider(for: .auto) == .applePrivateCloud)
        #expect(iphone17ProEN.isSpeechEngineSupported(.cohereNano))
        #expect(iphone17ProEN.isCleanupProviderSupported(.localCleanup))
        #expect(iphone17ProEN.isCleanupProviderSupported(.applePrivateCloud))

        let iphone16ES = DeviceHardwareProfile(
            physicalMemory: 8_000_000_000,
            supportsApple9NeuralEngine: true,
            isAppleIntelligenceHardwareEligible: true,
            freeDiskSpaceBytes: 20_000_000_000,
            preferredLanguages: ["es-US", "en-US"]
        )
        let cfg8ES = iphone16ES.recommendedFreshInstallConfig()
        #expect(cfg8ES.transcriptionEngine == .cohereNano)
        #expect(cfg8ES.provider == .applePrivateCloud)
        #expect(cfg8ES.language == "es")

        let iphone15Low = DeviceHardwareProfile(
            physicalMemory: 6_000_000_000,
            supportsApple9NeuralEngine: false,
            isAppleIntelligenceHardwareEligible: false,
            freeDiskSpaceBytes: 20_000_000_000,
            preferredLanguages: ["en-US"]
        )
        let cfg6EN = iphone15Low.recommendedFreshInstallConfig()
        #expect(cfg6EN.transcriptionEngine == .appleSpeech)
        #expect(cfg6EN.provider == .off)
        #expect(cfg6EN.displayActiveProvider(for: iphone15Low) == nil)
        #expect(iphone15Low.recommendedSpeechEngine == .appleSpeech)
        #expect(iphone15Low.recommendedCleanupProvider(for: .english) == .off)
        #expect(iphone15Low.speechEngineUnavailableReason(.cohereNano) == "Requires 8 GB of memory")
        #expect(iphone15Low.cleanupProviderUnavailableReason(.localCleanup) == "Requires 8 GB of memory")
        #expect(iphone15Low.cleanupProviderUnavailableReason(.applePrivateCloud) == "Requires Apple Intelligence")
        #expect(iphone15Low.cleanupProviderUnavailableReason(.appleIntelligence) == "Requires Apple Intelligence")
        #expect(iphone15Low.isCleanupProviderSupported(.chatGPT))
        #expect(iphone15Low.isCleanupProviderSupported(.openAIFast))

        // Choosing ChatGPT on < 8 GB surfaces it as the displayActiveProvider even while cleanup is off.
        var chosenCloud = cfg6EN
        chosenCloud.lastActiveProvider = .chatGPT
        #expect(chosenCloud.displayActiveProvider(for: iphone15Low) == .chatGPT)

        // Low free storage (< 3.45 GB) falls back cleanup from Clear Local to Apple Private Cloud while keeping Cohere Nano when >= 1.5 GB.
        let lowDisk8GB = DeviceHardwareProfile(
            physicalMemory: 8_000_000_000,
            supportsApple9NeuralEngine: true,
            isAppleIntelligenceHardwareEligible: true,
            freeDiskSpaceBytes: 2_000_000_000,
            preferredLanguages: ["en-US"]
        )
        let cfgLowDisk = lowDisk8GB.recommendedFreshInstallConfig()
        #expect(cfgLowDisk.transcriptionEngine == .cohereNano)
        #expect(cfgLowDisk.provider == .applePrivateCloud)

        // Already-installed local models are never downgraded when free storage drops post-install.
        let cfgLowDiskInstalled = lowDisk8GB.recommendedFreshInstallConfig(
            isCohereNanoInstalled: true,
            isClearLocalInstalled: true
        )
        #expect(cfgLowDiskInstalled.transcriptionEngine == .cohereNano)
        #expect(cfgLowDiskInstalled.provider == .localCleanup)

        // Very low storage (< 1.5 GB) skips both local model downloads on fresh install,
        // unless those models are already installed on disk.
        let veryLowDisk = DeviceHardwareProfile(
            physicalMemory: 8_000_000_000,
            supportsApple9NeuralEngine: true,
            isAppleIntelligenceHardwareEligible: true,
            freeDiskSpaceBytes: 800_000_000,
            preferredLanguages: ["en-US"]
        )
        let cfgVeryLowDisk = veryLowDisk.recommendedFreshInstallConfig()
        #expect(cfgVeryLowDisk.transcriptionEngine == .appleSpeech)
        #expect(cfgVeryLowDisk.provider == .applePrivateCloud)
        let cfgVeryLowDiskInstalled = veryLowDisk.recommendedFreshInstallConfig(
            isCohereNanoInstalled: true,
            isClearLocalInstalled: true
        )
        #expect(cfgVeryLowDiskInstalled.transcriptionEngine == .cohereNano)
        #expect(cfgVeryLowDiskInstalled.provider == .localCleanup)

        // `persistConfigIfUnset` locks in fresh defaults across processes without overwriting saved configs.
        let persistSuite = "test.cleardictation.persistIfUnset.\(UUID().uuidString)"
        defer { cleanupSuite(persistSuite) }
        let freshStore = DictationSettingsStore(suiteName: persistSuite, hardwareProfile: iphone17ProEN)
        #expect(freshStore.persistConfigIfUnset(freshStore.loadConfig()) == true)
        let lowDiskKeyboardStore = DictationSettingsStore(suiteName: persistSuite, hardwareProfile: veryLowDisk)
        #expect(lowDiskKeyboardStore.loadConfig().transcriptionEngine == .cohereNano)
        #expect(lowDiskKeyboardStore.loadConfig().provider == .localCleanup)
        var modified = lowDiskKeyboardStore.loadConfig()
        modified.provider = .chatGPT
        #expect(lowDiskKeyboardStore.persistConfigIfUnset(modified) == false)
        #expect(lowDiskKeyboardStore.loadConfig().provider == .localCleanup)

        // 8 GB+ device without Apple Intelligence eligibility (e.g. regional restriction) still defaults English to Clear Local.
        let noAI8GB = DeviceHardwareProfile(
            physicalMemory: 8_000_000_000,
            supportsApple9NeuralEngine: true,
            isAppleIntelligenceHardwareEligible: false,
            freeDiskSpaceBytes: 20_000_000_000,
            preferredLanguages: ["en-US"]
        )
        let cfgNoAI = noAI8GB.recommendedFreshInstallConfig()
        #expect(cfgNoAI.transcriptionEngine == .cohereNano)
        #expect(cfgNoAI.provider == .localCleanup)
        #expect(noAI8GB.recommendedCleanupProvider(for: .english) == .localCleanup)
        #expect(noAI8GB.recommendedCleanupProvider(for: .spanish) == .off)

        // Simulator model identifier mapping faithfully reproduces real iPhone RAM/silicon tiers.
        #expect(DeviceHardwareProfile.simulatedHardwareSpec(for: "iPhone15,4")?.physicalMemory == 6_000_000_000)
        #expect(DeviceHardwareProfile.simulatedHardwareSpec(for: "iPhone15,4")?.supportsApple9NeuralEngine == false)
        #expect(DeviceHardwareProfile.simulatedHardwareSpec(for: "iPhone16,1")?.physicalMemory == 8_000_000_000)
        #expect(DeviceHardwareProfile.simulatedHardwareSpec(for: "iPhone17,3")?.physicalMemory == 8_000_000_000)
        #expect(DeviceHardwareProfile.simulatedHardwareSpec(for: "iPhone18,3")?.physicalMemory == 8_000_000_000)
        #expect(DeviceHardwareProfile.simulatedHardwareSpec(for: "iPhone18,1")?.physicalMemory == 12_000_000_000)
        #expect(DeviceHardwareProfile.simulatedHardwareSpec(for: "iPhone19,4")?.physicalMemory == 12_000_000_000)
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

    @Test("Clear Local hides Auto, tracks effective cleanup state, and preserves/restores remembered Auto across provider transitions")
    func clearLocalEffectiveCleanupAndLanguageTransitions() throws {
        // Provider capabilities.
        #expect(CleanupProvider.localCleanup.supportsAutoLanguage == false)
        #expect(CleanupProvider.localCleanup.supportsCleanup(for: .english) == true)
        #expect(CleanupProvider.localCleanup.supportsCleanup(for: .spanish) == false)
        #expect(CleanupProvider.localCleanup.supportsCleanup(for: .auto) == false)
        for provider in CleanupProvider.allCases where provider != .localCleanup && provider != .off {
            #expect(provider.supportsAutoLanguage == true)
            #expect(provider.supportsCleanup(for: .english) == true)
            #expect(provider.supportsCleanup(for: .spanish) == true)
            #expect(provider.supportsCleanup(for: .auto) == true)
        }
        #expect(CleanupProvider.off.supportsAutoLanguage == true)
        #expect(CleanupProvider.off.supportsCleanup(for: .english) == false)

        // 1. Auto -> Clear Local resolves visibly to EN and remembers Auto until leaving Clear Local.
        var cfg = DictationConfig.default
        cfg.provider = .applePrivateCloud
        cfg.language = DictationLanguage.auto.rawValue
        #expect(cfg.availableLanguages == [.auto, .english, .spanish])
        #expect(cfg.resolvedLanguage == .auto)
        #expect(cfg.effectiveCleanupState == .active(.applePrivateCloud))

        cfg.applyProviderChange(.localCleanup)
        #expect(cfg.provider == .localCleanup)
        #expect(cfg.language == "en")
        #expect(cfg.resolvedLanguage == .english)
        #expect(cfg.rememberedAutoLanguage == true)
        #expect(cfg.availableLanguages == [.english, .spanish])
        #expect(cfg.effectiveCleanupState == .active(.localCleanup))
        #expect(cfg.needsLocalCleanupModel == true)

        // Leaving Clear Local without explicit language selection restores Auto.
        cfg.applyProviderChange(.applePrivateCloud)
        #expect(cfg.language == "auto")
        #expect(cfg.resolvedLanguage == .auto)
        #expect(cfg.rememberedAutoLanguage == false)
        #expect(cfg.availableLanguages == [.auto, .english, .spanish])

        // 2. Explicit language selection after Auto -> Clear Local clears rememberedAutoLanguage.
        cfg.applyProviderChange(.localCleanup)
        #expect(cfg.rememberedAutoLanguage == true)
        cfg.applyLanguageSelection(.english)
        #expect(cfg.rememberedAutoLanguage == false)
        cfg.applyProviderChange(.applePrivateCloud)
        #expect(cfg.resolvedLanguage == .english)

        // 3. Spanish -> Clear Local preserves Spanish (never silently switches) and enters Speech only bypass.
        cfg.applyLanguageSelection(.spanish)
        cfg.applyProviderChange(.localCleanup)
        #expect(cfg.resolvedLanguage == .spanish)
        #expect(cfg.availableLanguages == [.english, .spanish])
        #expect(cfg.effectiveCleanupState == .bypassedForLanguage(.localCleanup, .spanish))
        #expect(cfg.isEffectiveCleanupActive == false)
        #expect(cfg.isCleanupBypassedForLanguage == true)
        #expect(cfg.needsLocalCleanupModel == false)

        // 4. Clear Local + Spanish -> Off keeps Spanish, restores 3 languages, and flags English-switch confirmation.
        cfg.setCleanupEnabled(false)
        #expect(cfg.provider == .off)
        #expect(cfg.lastActiveProvider == .localCleanup)
        #expect(cfg.resolvedLanguage == .spanish)
        #expect(cfg.availableLanguages == [.auto, .english, .spanish])
        #expect(cfg.effectiveCleanupState == .off)
        #expect(cfg.requiresEnglishSwitchToEnableStyle == true)

        // 5. Switching to English and enabling a style activates Clear Local in English with the chosen style.
        cfg.switchToEnglishAndEnableStyle(.polishedEmail)
        #expect(cfg.provider == .localCleanup)
        #expect(cfg.resolvedLanguage == .english)
        #expect(cfg.style == .polishedEmail)
        #expect(cfg.effectiveCleanupState == .active(.localCleanup))
        #expect(cfg.requiresEnglishSwitchToEnableStyle == false)

        // 6. Legacy JSON with provider=localCleanup and language=auto resolves visibly to EN while keeping Codable defaults safe.
        let legacyAutoLocal = Data(#"{"provider":"localCleanup","language":"auto"}"#.utf8)
        let decodedLegacy = try JSONDecoder().decode(DictationConfig.self, from: legacyAutoLocal)
        #expect(decodedLegacy.rememberedAutoLanguage == false)
        #expect(decodedLegacy.resolvedLanguage == .english)
        #expect(decodedLegacy.availableLanguages == [.english, .spanish])
        #expect(decodedLegacy.effectiveCleanupState == .active(.localCleanup))

        // 7. rememberedAutoLanguage round-trips through JSONEncoder/JSONDecoder.
        var remembered = DictationConfig.default
        remembered.language = "auto"
        remembered.applyProviderChange(.localCleanup)
        let encoded = try JSONEncoder().encode(remembered)
        let roundTripped = try JSONDecoder().decode(DictationConfig.self, from: encoded)
        #expect(roundTripped.rememberedAutoLanguage == true)
        #expect(roundTripped.language == "en")
    }

    @Test("Apple Speech hides Auto, preserves remembered Auto across engine and Clear Local transitions, and resolves legacy Auto to English")
    func appleSpeechAutoLanguageGatingAndTransitions() throws {
        #expect(TranscriptionEngine.cohereNano.supportsAutoLanguage == true)
        #expect(TranscriptionEngine.appleSpeech.supportsAutoLanguage == false)

        // 1. Cohere Nano + Auto -> Apple Speech hides Auto, resolves to EN, and remembers Auto.
        var cfg = DictationConfig.default
        cfg.transcriptionEngine = .cohereNano
        cfg.provider = .applePrivateCloud
        cfg.language = DictationLanguage.auto.rawValue
        #expect(cfg.supportsAutoLanguage == true)
        #expect(cfg.availableLanguages == [.auto, .english, .spanish])
        #expect(cfg.resolvedLanguage == .auto)

        cfg.applyTranscriptionEngineChange(.appleSpeech)
        #expect(cfg.transcriptionEngine == .appleSpeech)
        #expect(cfg.supportsAutoLanguage == false)
        #expect(cfg.language == "en")
        #expect(cfg.resolvedLanguage == .english)
        #expect(cfg.rememberedAutoLanguage == true)
        #expect(cfg.availableLanguages == [.english, .spanish])

        // Returning to Cohere Nano restores Auto when no explicit language was selected in between.
        cfg.applyTranscriptionEngineChange(.cohereNano)
        #expect(cfg.supportsAutoLanguage == true)
        #expect(cfg.language == "auto")
        #expect(cfg.resolvedLanguage == .auto)
        #expect(cfg.rememberedAutoLanguage == false)
        #expect(cfg.availableLanguages == [.auto, .english, .spanish])

        // 2. Crossing both Apple Speech and Clear Local preserves rememberedAutoLanguage until both gates clear.
        cfg.applyTranscriptionEngineChange(.appleSpeech)
        cfg.applyProviderChange(.localCleanup)
        #expect(cfg.rememberedAutoLanguage == true)
        #expect(cfg.availableLanguages == [.english, .spanish])

        cfg.applyTranscriptionEngineChange(.cohereNano)
        #expect(cfg.resolvedLanguage == .english)
        #expect(cfg.rememberedAutoLanguage == true)
        #expect(cfg.availableLanguages == [.english, .spanish])

        cfg.applyProviderChange(.applePrivateCloud)
        #expect(cfg.resolvedLanguage == .auto)
        #expect(cfg.rememberedAutoLanguage == false)
        #expect(cfg.availableLanguages == [.auto, .english, .spanish])

        // Reverse order: Clear Local -> Apple Speech -> Apple Private Cloud (still gated) -> Cohere Nano (restores Auto).
        cfg.applyProviderChange(.localCleanup)
        cfg.applyTranscriptionEngineChange(.appleSpeech)
        cfg.applyProviderChange(.applePrivateCloud)
        #expect(cfg.resolvedLanguage == .english)
        #expect(cfg.rememberedAutoLanguage == true)
        #expect(cfg.availableLanguages == [.english, .spanish])

        cfg.applyTranscriptionEngineChange(.cohereNano)
        #expect(cfg.resolvedLanguage == .auto)
        #expect(cfg.rememberedAutoLanguage == false)

        // 3. Explicit language selection while on Apple Speech clears rememberedAutoLanguage.
        cfg.applyTranscriptionEngineChange(.appleSpeech)
        #expect(cfg.rememberedAutoLanguage == true)
        cfg.applyLanguageSelection(.english)
        #expect(cfg.rememberedAutoLanguage == false)
        cfg.applyTranscriptionEngineChange(.cohereNano)
        #expect(cfg.resolvedLanguage == .english)

        // Explicit Spanish is preserved when switching to Apple Speech, and Cleanup Off keeps Auto hidden on Apple Speech.
        cfg.applyLanguageSelection(.spanish)
        cfg.applyTranscriptionEngineChange(.appleSpeech)
        #expect(cfg.resolvedLanguage == .spanish)
        #expect(cfg.availableLanguages == [.english, .spanish])
        cfg.setCleanupEnabled(false)
        #expect(cfg.provider == .off)
        #expect(cfg.resolvedLanguage == .spanish)
        #expect(cfg.availableLanguages == [.english, .spanish])

        // Attempting to select Auto on Apple Speech clamps to English.
        cfg.applyLanguageSelection(.auto)
        #expect(cfg.language == "en")
        #expect(cfg.resolvedLanguage == .english)
        #expect(cfg.rememberedAutoLanguage == false)

        // 4. Legacy saved JSON with appleSpeech + language="auto" resolves cleanly to English.
        let legacyAppleAuto = Data(#"{"transcriptionEngine":"appleSpeech","provider":"applePrivateCloud","language":"auto"}"#.utf8)
        let decodedLegacy = try JSONDecoder().decode(DictationConfig.self, from: legacyAppleAuto)
        #expect(decodedLegacy.supportsAutoLanguage == false)
        #expect(decodedLegacy.resolvedLanguage == .english)
        #expect(decodedLegacy.availableLanguages == [.english, .spanish])

        // 5. Migrating a < 8 GB removed-direct-audio config with Auto onto Apple Speech resolves to English and remembers Auto.
        let suite = "wehbellc.ClearDictation.tests.appleAutoMigration.\(UUID().uuidString)"
        defer { cleanupSuite(suite) }
        let lowRAMStore = DictationSettingsStore(suiteName: suite, isCohereNanoEligible: false)
        let legacyOpenAIAuto = Data(#"{"provider":"openAIAudio","language":"auto"}"#.utf8)
        UserDefaults(suiteName: suite)?.set(legacyOpenAIAuto, forKey: "clearDictation.config.v1")
        let migrated = lowRAMStore.loadConfig()
        #expect(migrated.transcriptionEngine == .appleSpeech)
        #expect(migrated.language == "en")
        #expect(migrated.resolvedLanguage == .english)
        #expect(migrated.rememberedAutoLanguage == true)
        #expect(migrated.availableLanguages == [.english, .spanish])
    }

    @Test("Setup choice confirmation distinguishes fresh installs from existing users and tracks download heartbeats")
    func setupChoiceConfirmationAndDownloadHeartbeat() {
        // 1. Truly fresh install starts unconfirmed, even after keyboard verifies Full Access in Step 2.
        let freshSuite = "wehbellc.ClearDictation.tests.setupConfirm.fresh.\(UUID().uuidString)"
        defer { cleanupSuite(freshSuite) }
        let freshStore = DictationSettingsStore(
            suiteName: freshSuite,
            isCohereNanoInstalled: false,
            isClearLocalInstalled: false
        )
        #expect(freshStore.hasConfirmedSetupChoice() == false)
        freshStore.recordKeyboardFullAccessVerified()
        #expect(freshStore.hasConfirmedSetupChoice() == false)

        freshStore.setSetupChoiceConfirmed(true)
        #expect(freshStore.hasConfirmedSetupChoice() == true)
        freshStore.setSetupChoiceConfirmed(false)
        #expect(freshStore.hasConfirmedSetupChoice() == false)

        // 2. Existing install with saved config migrates to confirmed automatically.
        let configSuite = "wehbellc.ClearDictation.tests.setupConfirm.config.\(UUID().uuidString)"
        defer { cleanupSuite(configSuite) }
        let configStore = DictationSettingsStore(
            suiteName: configSuite,
            isCohereNanoInstalled: false,
            isClearLocalInstalled: false
        )
        configStore.saveConfig(DictationConfig.default)
        #expect(configStore.hasConfirmedSetupChoice() == true)

        // 3. Existing install with dictation history or installed local model migrates to confirmed automatically.
        let historySuite = "wehbellc.ClearDictation.tests.setupConfirm.history.\(UUID().uuidString)"
        defer { cleanupSuite(historySuite) }
        let historyStore = DictationSettingsStore(
            suiteName: historySuite,
            isCohereNanoInstalled: false,
            isClearLocalInstalled: false
        )
        historyStore.appendHistory(
            DictationHistoryItem(
                rawTranscript: "hello",
                cleanedText: "Hello.",
                provider: .applePrivateCloud,
                model: "Apple Private Cloud",
                transcriptionMs: 50,
                cleanupMs: 80
            )
        )
        #expect(historyStore.hasConfirmedSetupChoice() == true)

        let modelSuite = "wehbellc.ClearDictation.tests.setupConfirm.model.\(UUID().uuidString)"
        defer { cleanupSuite(modelSuite) }
        let modelStore = DictationSettingsStore(
            suiteName: modelSuite,
            isCohereNanoInstalled: true,
            isClearLocalInstalled: false
        )
        #expect(modelStore.hasConfirmedSetupChoice() == true)

        // 4. Active download heartbeat and persistent background download state respect TTL and clear cleanly.
        let t0 = Date(timeIntervalSinceReferenceDate: 500_000)
        #expect(freshStore.isModelDownloadActive(now: t0) == false)
        freshStore.recordActiveModelDownloadHeartbeat(at: t0)
        #expect(freshStore.isModelDownloadActive(now: t0.addingTimeInterval(10), ttl: 20) == true)
        #expect(freshStore.isModelDownloadActive(now: t0.addingTimeInterval(25), ttl: 20) == false)
        freshStore.clearActiveModelDownloadHeartbeat()
        #expect(freshStore.isModelDownloadActive(now: t0.addingTimeInterval(1), ttl: 20) == false)

        freshStore.recordBackgroundModelDownloadActive(at: t0)
        #expect(freshStore.isModelDownloadActive(now: t0.addingTimeInterval(300), ttl: 20, backgroundTTL: 3600) == true)
        #expect(freshStore.isModelDownloadActive(now: t0.addingTimeInterval(4000), ttl: 20, backgroundTTL: 3600) == false)
        freshStore.clearBackgroundModelDownloadActive()
        #expect(freshStore.isModelDownloadActive(now: t0.addingTimeInterval(1), ttl: 20, backgroundTTL: 3600) == false)
    }

    @Test("OnboardingSetupPlan resolves all 6 device, language, disk, and Apple Intelligence scenarios cleanly")
    func onboardingSetupPlanMatrix() {
        #expect(TranscriptionEngine.cohereNano.shortName == "Clear Speech")
        #expect(CleanupProvider.localCleanup.displayName == "Clear Cleanup")

        let en8GB = DeviceHardwareProfile(
            physicalMemory: 8_000_000_000,
            supportsApple9NeuralEngine: true,
            isAppleIntelligenceHardwareEligible: true,
            freeDiskSpaceBytes: 20_000_000_000,
            preferredLanguages: ["en-US"]
        )

        // 1. 8 GB+ English, sufficient disk, Apple Intelligence ready -> On-Device [Recommended] vs Apple Private Cloud.
        let case1 = OnboardingSetupPlan.resolve(
            hardware: en8GB,
            language: .english,
            pccAvailability: .available(approachingLimit: false),
            isCohereInstalled: false,
            isClearLocalInstalled: false,
            isChatGPTConnected: false,
            isClearLocalDownloadConfigured: true
        )
        #expect(case1.options.map(\.kind) == [.onDevice, .applePrivateCloud])
        #expect(case1.defaultSelectionID == OnboardingSetupOption.Kind.onDevice.rawValue)
        #expect(case1.options[0].badge == "Recommended")
        #expect(case1.options[0].metadata.contains("Clear Speech + Clear Cleanup"))
        #expect(case1.options[0].requiresCohereDownload == true)
        #expect(case1.options[0].requiresClearLocalDownload == true)
        #expect(case1.options[1].requiresAnyDownload == false)
        #expect(case1.showsQuietSpeechOnlyLink == false)

        // 2. 8 GB+ English, sufficient disk, Apple Intelligence off -> On-Device [Recommended] vs ChatGPT + quiet Speech Only link.
        let case2 = OnboardingSetupPlan.resolve(
            hardware: en8GB,
            language: .english,
            pccAvailability: .systemNotReady,
            isCohereInstalled: false,
            isClearLocalInstalled: false,
            isChatGPTConnected: false,
            isClearLocalDownloadConfigured: true
        )
        #expect(case2.options.map(\.kind) == [.onDevice, .chatGPT])
        #expect(case2.defaultSelectionID == OnboardingSetupOption.Kind.onDevice.rawValue)
        #expect(case2.options[1].requiresChatGPTSignIn == true)
        #expect(case2.showsQuietSpeechOnlyLink == true)

        // 3. 8 GB+ Spanish, Apple Intelligence ready -> Clear Speech + Apple Cloud [Recommended] vs Apple Built-In.
        let case3 = OnboardingSetupPlan.resolve(
            hardware: en8GB,
            language: .spanish,
            pccAvailability: .available(approachingLimit: false),
            isCohereInstalled: false,
            isClearLocalInstalled: false,
            isChatGPTConnected: false,
            isClearLocalDownloadConfigured: true
        )
        #expect(case3.options.map(\.kind) == [.cohereAppleCloud, .applePrivateCloud])
        #expect(case3.defaultSelectionID == OnboardingSetupOption.Kind.cohereAppleCloud.rawValue)
        #expect(case3.options[0].title == "Clear Speech + Apple Cloud")
        #expect(case3.options[0].requiresCohereDownload == true)
        #expect(case3.options[0].requiresClearLocalDownload == false)

        // 4. 8 GB+ Spanish, Apple Intelligence off -> Clear Speech + ChatGPT [Recommended] vs Speech Only.
        let case4 = OnboardingSetupPlan.resolve(
            hardware: en8GB,
            language: .spanish,
            pccAvailability: .systemNotReady,
            isCohereInstalled: false,
            isClearLocalInstalled: false,
            isChatGPTConnected: false,
            isClearLocalDownloadConfigured: true
        )
        #expect(case4.options.map(\.kind) == [.cohereChatGPT, .speechOnly])
        #expect(case4.defaultSelectionID == OnboardingSetupOption.Kind.cohereChatGPT.rawValue)
        #expect(case4.options[0].requiresChatGPTSignIn == true)
        #expect(case4.options[0].requiresCohereDownload == true)
        #expect(case4.options[1].cleanupProvider == .off)

        // 5. 8 GB+ English, Low Disk (< 3.45 GB) -> Apple Private Cloud [Recommended] + disabled On-Device with storage reason.
        let lowDisk8GB = DeviceHardwareProfile(
            physicalMemory: 8_000_000_000,
            supportsApple9NeuralEngine: true,
            isAppleIntelligenceHardwareEligible: true,
            freeDiskSpaceBytes: 2_000_000_000,
            preferredLanguages: ["en-US"]
        )
        let case5 = OnboardingSetupPlan.resolve(
            hardware: lowDisk8GB,
            language: .english,
            pccAvailability: .available(approachingLimit: false),
            isCohereInstalled: false,
            isClearLocalInstalled: false,
            isChatGPTConnected: false,
            isClearLocalDownloadConfigured: true
        )
        #expect(case5.options.map(\.kind) == [.applePrivateCloud, .onDevice])
        #expect(case5.defaultSelectionID == OnboardingSetupOption.Kind.applePrivateCloud.rawValue)
        #expect(case5.options[0].badge == "Recommended")
        #expect(case5.options[1].isAvailable == false)
        #expect(case5.options[1].unavailableReason?.contains("free storage") == true)

        // 6. Older iPhone (< 8 GB) -> Sign in with ChatGPT [Recommended] vs Speech Only.
        let lowRAM = DeviceHardwareProfile(
            physicalMemory: 6_000_000_000,
            supportsApple9NeuralEngine: false,
            isAppleIntelligenceHardwareEligible: false,
            freeDiskSpaceBytes: 20_000_000_000,
            preferredLanguages: ["en-US"]
        )
        let case6 = OnboardingSetupPlan.resolve(
            hardware: lowRAM,
            language: .english,
            pccAvailability: .deviceNotEligible,
            isCohereInstalled: false,
            isClearLocalInstalled: false,
            isChatGPTConnected: false,
            isClearLocalDownloadConfigured: true
        )
        #expect(case6.options.map(\.kind) == [.chatGPT, .speechOnly])
        #expect(case6.defaultSelectionID == OnboardingSetupOption.Kind.chatGPT.rawValue)
        #expect(case6.options[0].badge == "Recommended")
        #expect(case6.options[0].requiresChatGPTSignIn == true)
        #expect(case6.options[1].cleanupProvider == .off)
        #expect(case6.footerNote?.contains("iPhone 15 Pro") == true)
    }

    @Test("KeepMicReadyDuration exposes all five options, timeouts, and backward-compatible decoding")
    func keepMicReadyDurationAndStartupMetricsDecoding() throws {
        #expect(KeepMicReadyDuration.allCases == [.off, .oneMinute, .twoMinutes, .fiveMinutes, .whileOpen])
        #expect(KeepMicReadyDuration.allCases.map(\.displayName) == [
            "Off", "1 Minute", "2 Minutes", "5 Minutes", "While Open"
        ])
        #expect(KeepMicReadyDuration.off.isEnabled == false)
        #expect(KeepMicReadyDuration.off.idleTimeoutSeconds == nil)
        #expect(KeepMicReadyDuration.oneMinute.idleTimeoutSeconds == 60)
        #expect(KeepMicReadyDuration.twoMinutes.idleTimeoutSeconds == 120)
        #expect(KeepMicReadyDuration.fiveMinutes.idleTimeoutSeconds == 300)
        #expect(KeepMicReadyDuration.whileOpen.isEnabled == true)
        #expect(KeepMicReadyDuration.whileOpen.idleTimeoutSeconds == nil)

        // Default config starts with Keep Mic Ready off.
        #expect(DictationConfig.default.keepMicReady == .off)

        // Legacy saved config JSON without `keepMicReady` decodes cleanly to `.off`.
        let legacyConfigJSON = Data(#"{"provider":"applePrivateCloud","language":"en"}"#.utf8)
        let decodedLegacy = try JSONDecoder().decode(DictationConfig.self, from: legacyConfigJSON)
        #expect(decodedLegacy.keepMicReady == .off)

        // Round-trip persistence for each option.
        for duration in KeepMicReadyDuration.allCases {
            var cfg = DictationConfig.default
            cfg.keepMicReady = duration
            let encoded = try JSONEncoder().encode(cfg)
            let roundTripped = try JSONDecoder().decode(DictationConfig.self, from: encoded)
            #expect(roundTripped.keepMicReady == duration)
        }

        // Legacy CaptureStartupMetrics JSON without `reusedMicStream` defaults to false.
        let legacyMetricsJSON = Data(#"{"totalMs":450,"pageWaitMs":0,"reusedWebView":true,"reusedAudioContext":false,"watchdogRecovered":false}"#.utf8)
        let decodedMetrics = try JSONDecoder().decode(CaptureStartupMetrics.self, from: legacyMetricsJSON)
        #expect(decodedMetrics.reusedMicStream == false)

        let hotMetrics = CaptureStartupMetrics(totalMs: 18, getUserMediaMs: 0, reusedWebView: true, reusedAudioContext: true, reusedMicStream: true)
        let roundTrippedMetrics = try JSONDecoder().decode(CaptureStartupMetrics.self, from: JSONEncoder().encode(hotMetrics))
        #expect(roundTrippedMetrics.reusedMicStream == true)
        #expect(roundTrippedMetrics.getUserMediaMs == 0)
    }
}

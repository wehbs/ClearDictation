import Foundation
#if canImport(FoundationModels)
import FoundationModels
#endif

public enum AppleOnDeviceAvailability: Equatable, Sendable {
    case available
    case deviceNotEligible
    case appleIntelligenceNotEnabled
    case modelNotReady
    case unsupportedPlatform

    public var isAvailable: Bool {
        self == .available
    }

    public var shortStatus: String {
        switch self {
        case .available:
            "Ready on device"
        case .deviceNotEligible:
            "Not supported on this device"
        case .appleIntelligenceNotEnabled:
            "Apple Intelligence is off"
        case .modelNotReady:
            "Downloading Apple model…"
        case .unsupportedPlatform:
            #if os(macOS)
            "Requires macOS 26+"
            #else
            "Requires iOS 27+"
            #endif
        }
    }

    public var detailMessage: String {
        switch self {
        case .available:
            "Uses Apple's on-device model with your Dictionary, Style, and Custom Instructions. Works 100% offline."
        case .deviceNotEligible:
            "AI cleanup requires an Apple Intelligence–compatible iPhone (iPhone 15 Pro or newer). Clear Dictation still works on this iPhone using raw on-device transcription."
        case .appleIntelligenceNotEnabled:
            "Turn on Apple Intelligence in iOS Settings → Apple Intelligence & Siri for AI cleanup. Until then, Clear Dictation inserts your raw on-device transcript."
        case .modelNotReady:
            "iOS is still preparing the on-device Apple model. Connect to Wi-Fi and check back shortly—Clear Dictation inserts your raw on-device transcript in the meantime."
        case .unsupportedPlatform:
            #if os(macOS)
            "Apple On-Device cleanup requires macOS 26 or later."
            #else
            "Apple On-Device cleanup requires iOS 27 or later."
            #endif
        }
    }
}

public enum AppleOnDeviceCleanupError: LocalizedError, Equatable, Sendable {
    case unavailable(AppleOnDeviceAvailability)
    case recoverableFallback(String)

    public var fallbackReason: CleanupFallbackReason {
        switch self {
        case .unavailable:
            return .unavailable
        case .recoverableFallback(let reason):
            if reason.localizedCaseInsensitiveContains("guardrail")
                || reason.localizedCaseInsensitiveContains("refus")
                || reason.localizedCaseInsensitiveContains("safety")
            {
                return .guardrailRefusal
            }
            if reason.localizedCaseInsensitiveContains("timed out")
                || reason.localizedCaseInsensitiveContains("timeout")
            {
                return .timeout
            }
            if reason.localizedCaseInsensitiveContains("empty") {
                return .emptyResponse
            }
            if reason.localizedCaseInsensitiveContains("unavailable") {
                return .unavailable
            }
            return .error
        }
    }

    public var fallbackDetail: String {
        switch self {
        case .unavailable(let status):
            status.shortStatus
        case .recoverableFallback(let reason):
            reason
        }
    }

    public var errorDescription: String? {
        switch self {
        case .unavailable(let status):
            status.detailMessage
        case .recoverableFallback(let reason):
            reason
        }
    }
}

#if canImport(FoundationModels)
@available(iOS 26.0, macOS 26.0, *)
@Generable
private struct AppleCleanedDictation {
    @Guide(description: "The final cleaned dictation text only, with no quotes, labels, or commentary.")
    var cleanedText: String
}
#endif

public enum AppleOnDeviceCleaner {
    /// Conservative character cap for the dictionary block so instructions + dictionary + snippets + transcript
    /// + response stay comfortably inside Apple's 4,096-token context window.
    public static let maxDictionaryCharacters = 3_200
    public static let maxSnippetsCharacters = 1_200
    public static let maxCustomInstructionsCharacters = 800

    public static func availability() -> AppleOnDeviceAvailability {
        #if canImport(FoundationModels)
        if #available(iOS 26.0, macOS 26.0, *) {
            let model = SystemLanguageModel(
                useCase: .general,
                guardrails: .permissiveContentTransformations
            )
            return availability(for: model)
        }
        #endif
        return .unsupportedPlatform
    }

    #if canImport(FoundationModels)
    @available(iOS 26.0, macOS 26.0, *)
    private static func availability(for model: SystemLanguageModel) -> AppleOnDeviceAvailability {
        switch model.availability {
        case .available:
            return .available
        case .unavailable(.deviceNotEligible):
            return .deviceNotEligible
        case .unavailable(.appleIntelligenceNotEnabled):
            return .appleIntelligenceNotEnabled
        case .unavailable(.modelNotReady):
            return .modelNotReady
        @unknown default:
            return .modelNotReady
        }
    }
    #endif

    /// Builds compact instructions optimized for Apple's ~3B on-device model, injecting Style,
    /// Custom Instructions, and a token-budgeted Dictionary sorted by relevance to `rawTranscript`.
    public static func buildInstructions(
        config: DictationConfig,
        for rawTranscript: String = ""
    ) -> String {
        var sections: [String] = [ClearDictationConstants.systemPrompt(for: .appleIntelligence)]

        var styleLines: [String] = []
        if let styleInstruction = config.style.instruction {
            styleLines.append(styleInstruction)
        }
        let escapedCustom = ClearDictationConstants.escapeDelimiterTags(
            config.customInstructions.trimmingCharacters(in: .whitespacesAndNewlines),
            tags: ClearDictationConstants.protectedDelimiterTags
        )
        let custom = escapedCustom.count > maxCustomInstructionsCharacters
            ? String(escapedCustom.prefix(maxCustomInstructionsCharacters))
            : escapedCustom
        if !custom.isEmpty {
            styleLines.append(custom)
        }
        if !styleLines.isEmpty {
            sections.append("STYLE:\n" + styleLines.joined(separator: "\n"))
        }

        let dictionaryBlock = formatBudgetedDictionary(
            config.effectiveVocabulary,
            transcript: rawTranscript,
            maxCharacters: maxDictionaryCharacters,
            allowTruncateFirstLine: true
        )
        if !dictionaryBlock.isEmpty {
            sections.append("DICTIONARY (Target Spelling -> Context/Rule):\n" + dictionaryBlock)
        }

        let snippetsBlock = formatBudgetedDictionary(
            config.effectiveSnippets,
            transcript: rawTranscript,
            maxCharacters: maxSnippetsCharacters,
            allowTruncateFirstLine: false
        )
        if !snippetsBlock.isEmpty {
            sections.append("SNIPPETS (Spoken Trigger -> Exact Replacement):\n" + snippetsBlock)
        }

        return sections.joined(separator: "\n\n")
    }

    public static func clean(
        _ rawTranscript: String,
        config: DictationConfig,
        cursorContext: CursorContext? = nil
    ) async throws -> String {
        let trimmed = rawTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw DictationPipelineError.emptyTranscript
        }

        #if canImport(FoundationModels)
        if #available(iOS 26.0, macOS 26.0, *) {
            let model = SystemLanguageModel(
                useCase: .general,
                guardrails: .permissiveContentTransformations
            )
            let currentAvailability = availability(for: model)
            guard currentAvailability.isAvailable else {
                throw AppleOnDeviceCleanupError.unavailable(currentAvailability)
            }

            let prompt = ClearDictationConstants.formatUserPrompt(
                transcript: trimmed,
                cursorContext: cursorContext
            )
            let maxResponseTokens = max(512, trimmed.count + 256)

            @Sendable func execute(instructions: String) async throws -> String {
                try await CleanupTimeoutRace.run(
                    timeout: CleanupStreamTimeoutPolicy.onDeviceSafetyCeiling,
                    timeoutError: {
                        AppleOnDeviceCleanupError.recoverableFallback("Apple On-Device cleanup timed out.")
                    },
                    operation: {
                        let localModel = SystemLanguageModel(
                            useCase: .general,
                            guardrails: .permissiveContentTransformations
                        )
                        let session = LanguageModelSession(
                            model: localModel,
                            instructions: Instructions(instructions)
                        )
                        let options = GenerationOptions(
                            samplingMode: .greedy,
                            maximumResponseTokens: maxResponseTokens
                        )
                        let response = try await session.respond(
                            to: Prompt(prompt),
                            generating: AppleCleanedDictation.self,
                            options: options
                        )
                        let cleaned = ClearDictationConstants.normalizeAppleCleanupOutput(
                            response.content.cleanedText,
                            rawTranscript: trimmed,
                            cursorContext: cursorContext,
                            style: config.style
                        )
                        guard !cleaned.isEmpty else {
                            throw AppleOnDeviceCleanupError.recoverableFallback("On-device model returned empty text.")
                        }
                        return LocalCleanupPromptBuilder.expandUnexpandedSnippets(
                            in: cleaned,
                            snippets: config.effectiveSnippets,
                            rawTranscript: trimmed
                        )
                    }
                )
            }

            let instructions = buildInstructions(config: config, for: trimmed)
            do {
                return try await execute(instructions: instructions)
            } catch is CancellationError {
                throw CancellationError()
            } catch let error as AppleOnDeviceCleanupError {
                throw error
            } catch {
                if isAssetsUnavailable(error) {
                    throw AppleOnDeviceCleanupError.unavailable(.modelNotReady)
                }
                let hasRemovableContext = !config.effectiveVocabulary.isEmpty
                    || !config.effectiveSnippets.isEmpty
                    || !config.customInstructions.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                if isContextWindowExceeded(error), hasRemovableContext {
                    var trimmedConfig = config
                    trimmedConfig.vocabulary = [:]
                    trimmedConfig.customDictionaries = []
                    trimmedConfig.snippets = []
                    trimmedConfig.customInstructions = ""
                    do {
                        return try await execute(instructions: buildInstructions(config: trimmedConfig, for: trimmed))
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch let retryError as AppleOnDeviceCleanupError {
                        throw retryError
                    } catch {
                        throw AppleOnDeviceCleanupError.recoverableFallback(error.localizedDescription)
                    }
                }
                // Guardrail violations, context window overflow, or decoding snags fall back cleanly
                // so the user never loses their dictated text.
                throw AppleOnDeviceCleanupError.recoverableFallback(error.localizedDescription)
            }
        }
        #endif

        throw AppleOnDeviceCleanupError.unavailable(.unsupportedPlatform)
    }

    #if canImport(FoundationModels)
    @available(iOS 26.0, macOS 26.0, *)
    private static func isAssetsUnavailable(_ error: Error) -> Bool {
        if #available(iOS 27.0, macOS 27.0, *),
           let modelError = error as? SystemLanguageModel.Error,
           case .assetsUnavailable = modelError
        {
            return true
        }
        #if os(macOS)
        if let genError = error as? LanguageModelSession.GenerationError,
           case .assetsUnavailable = genError
        {
            return true
        }
        #endif
        return false
    }

    @available(iOS 26.0, macOS 26.0, *)
    private static func isContextWindowExceeded(_ error: Error) -> Bool {
        if #available(iOS 27.0, macOS 27.0, *),
           let lmError = error as? LanguageModelError,
           case .contextSizeExceeded = lmError
        {
            return true
        }
        #if os(macOS)
        if let genError = error as? LanguageModelSession.GenerationError,
           case .exceededContextWindowSize = genError
        {
            return true
        }
        #endif
        return false
    }
    #endif

    // MARK: - Helpers

    /// Formats dictionary entries compactly within `maxCharacters`, prioritizing entries that share
    /// words or 3-character prefixes with the raw transcript so large dictionaries still hit key terms.
    static func formatBudgetedDictionary(
        _ vocabulary: [String: String],
        transcript: String,
        maxCharacters: Int,
        allowTruncateFirstLine: Bool = true
    ) -> String {
        guard !vocabulary.isEmpty, maxCharacters > 0 else { return "" }

        let foldedTranscript = foldForMatching(transcript)
        let transcriptWords = Set(
            foldedTranscript
                .split { !$0.isLetter && !$0.isNumber }
                .map(String.init)
                .filter { $0.count >= 2 }
        )
        let transcriptPrefixes3 = Set(
            transcriptWords.filter { $0.count >= 3 }.map { String($0.prefix(3)) }
        )

        let scored: [(term: String, rule: String, score: Int)] = vocabulary.map { term, rule in
            (
                term: term,
                rule: rule,
                score: relevanceScore(
                    term: term,
                    rule: rule,
                    foldedTranscript: foldedTranscript,
                    words: transcriptWords,
                    prefixes3: transcriptPrefixes3
                )
            )
        }
        let prioritized = scored.sorted { lhs, rhs in
            if lhs.score != rhs.score {
                return lhs.score > rhs.score
            }
            return lhs.term.localizedCaseInsensitiveCompare(rhs.term) == .orderedAscending
        }

        var lines: [String] = []
        var usedChars = 0

        for entry in prioritized {
            let trimmedTerm = ClearDictationConstants.escapeDelimiterTags(
                entry.term.trimmingCharacters(in: .whitespacesAndNewlines),
                tags: ClearDictationConstants.protectedDelimiterTags
            )
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
            guard !trimmedTerm.isEmpty else { continue }

            let rawRule = ClearDictationConstants.escapeDelimiterTags(
                entry.rule.trimmingCharacters(in: .whitespacesAndNewlines),
                tags: ClearDictationConstants.protectedDelimiterTags
            )
            let safeRule: String
            if rawRule.contains("\n") || rawRule.contains("\r") {
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.withoutEscapingSlashes]
                if !allowTruncateFirstLine,
                   let data = try? encoder.encode(rawRule),
                   let encoded = String(data: data, encoding: .utf8) {
                    safeRule = encoded
                } else {
                    safeRule = rawRule
                        .replacingOccurrences(of: "\r\n", with: " ")
                        .replacingOccurrences(of: "\n", with: " ")
                        .replacingOccurrences(of: "\r", with: " ")
                }
            } else {
                safeRule = rawRule
            }

            var line = safeRule.isEmpty ? "- \(trimmedTerm)" : "- \(trimmedTerm): \(safeRule)"
            if lines.isEmpty && line.count > maxCharacters {
                guard allowTruncateFirstLine else { continue }
                line = String(line.prefix(maxCharacters))
            }
            let added = line.count + (lines.isEmpty ? 0 : 1)
            if usedChars + added > maxCharacters {
                if !allowTruncateFirstLine && line.count > maxCharacters {
                    continue
                }
                break
            }
            lines.append(line)
            usedChars += added
        }

        return lines.joined(separator: "\n")
    }

    private static func foldForMatching(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
    }

    private static func relevanceScore(
        term: String,
        rule: String,
        foldedTranscript: String,
        words: Set<String>,
        prefixes3: Set<String>
    ) -> Int {
        guard !foldedTranscript.isEmpty else { return 0 }
        var score = 0
        let foldedTerm = foldForMatching(term)
        if foldedTranscript.contains(foldedTerm) {
            score += 4
        }
        let termParts = foldedTerm.split { !$0.isLetter && !$0.isNumber }
        for part in termParts where part.count >= 3 {
            let prefix = String(part.prefix(3))
            if prefixes3.contains(prefix) {
                score += 2
            }
        }
        let ruleWords = foldForMatching(rule)
            .split { !$0.isLetter && !$0.isNumber }
            .map(String.init)
            .filter { $0.count >= 4 }
        for rw in ruleWords where words.contains(rw) {
            score += 2
        }
        return score
    }
}

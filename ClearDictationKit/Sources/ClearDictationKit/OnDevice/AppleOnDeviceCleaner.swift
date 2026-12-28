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
            "Works offline with Apple Intelligence."
        case .deviceNotEligible:
            "Apple On-Device isn’t available on this iPhone."
        case .appleIntelligenceNotEnabled:
            "Turn on Apple Intelligence in iOS Settings."
        case .modelNotReady:
            "Apple Intelligence is getting ready. Connect to Wi-Fi."
        case .unsupportedPlatform:
            #if os(macOS)
            "Requires macOS 26 or later."
            #else
            "Requires iOS 27 or later."
            #endif
        }
    }
}

public enum AppleOnDeviceCleanupError: LocalizedError, Equatable, Sendable {
    static let guardrailDescription = "On-device safety guardrail refused this transcript."
    static let timeoutDescription = "Apple On-Device cleanup timed out."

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

    /// Builds modular, token-budgeted instructions optimized for Apple's ~3B on-device model.
    /// Dynamically injects cursor, phonetic dictionary candidate (`context_first`), and transcript-matched
    /// voice snippet modules only when relevant to `rawTranscript`, minimizing noise inside the 4,096-token
    /// context window.
    public static func buildInstructions(
        config: DictationConfig,
        for rawTranscript: String = "",
        cursorContext: CursorContext? = nil,
        candidates: [LocalCleanupSpanRetriever.Candidate]? = nil
    ) -> String {
        var sections: [String] = [ClearDictationConstants.systemPrompt(for: .appleIntelligence)]

        var styleLines: [String] = []
        if let styleInstruction = config.style.instruction {
            styleLines.append(styleInstruction)
        }
        styleLines.append(contentsOf: config.formattingInstructions)
        let escapedCustom = ClearDictationConstants.escapeDelimiterTags(
            config.effectiveCustomInstructions,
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

        if let cursorContext,
           !cursorContext.beforeCursor.isEmpty || !cursorContext.afterCursor.isEmpty
        {
            sections.append(ClearDictationConstants.appleOnDeviceCursorModule)
        }

        let trimmedTranscript = rawTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedTranscript.isEmpty {
            let resolvedCandidates = candidates ?? LocalCleanupSpanRetriever.retrieveCandidates(
                vocabulary: config.effectiveVocabulary,
                transcript: trimmedTranscript
            )
            let candidateBlock = ClearDictationConstants.formatContextFirstCandidates(
                resolvedCandidates,
                compact: true,
                maxCharacters: maxDictionaryCharacters
            )
            if !candidateBlock.isEmpty {
                sections.append(ClearDictationConstants.appleOnDeviceDictionaryModule)
                sections.append(
                    "SPELLING CANDIDATES (NEVER copy descriptions into output — only use the exact Target Spelling if context matches):\n"
                        + candidateBlock
                )
            }
        } else {
            let dictionaryBlock = formatBudgetedDictionary(
                config.effectiveVocabulary,
                transcript: rawTranscript,
                maxCharacters: maxDictionaryCharacters,
                allowTruncateFirstLine: true
            )
            if !dictionaryBlock.isEmpty {
                sections.append("DICTIONARY (Target Spelling -> Context/Rule):\n" + dictionaryBlock)
            }
        }

        let activeSnippets = filterSnippetsMatchingTranscript(
            config.effectiveSnippets,
            transcript: trimmedTranscript
        )
        if !activeSnippets.isEmpty {
            let snippetsBlock = formatSnippetLines(
                activeSnippets,
                maxCharacters: maxSnippetsCharacters
            )
            if !snippetsBlock.isEmpty {
                sections.append(ClearDictationConstants.appleOnDeviceSnippetModule)
                sections.append(
                    "VOICE SNIPPETS (replace the entire trigger phrase with the exact replacement):\n"
                        + snippetsBlock
                )
            }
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

            let candidates = LocalCleanupSpanRetriever.retrieveCandidates(
                vocabulary: config.effectiveVocabulary,
                transcript: trimmed
            )
            let prompt = ClearDictationConstants.formatUserPrompt(
                transcript: trimmed,
                cursorContext: cursorContext
            )
            let maxResponseTokens = max(512, trimmed.count + 256)

            @Sendable func execute(
                instructions: String,
                activeCandidates: [LocalCleanupSpanRetriever.Candidate]
            ) async throws -> String {
                try await CleanupTimeoutRace.run(
                    timeout: CleanupStreamTimeoutPolicy.onDeviceSafetyCeiling,
                    timeoutError: {
                        AppleOnDeviceCleanupError.recoverableFallback(AppleOnDeviceCleanupError.timeoutDescription)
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
                            options: options
                        )
                        let normalized = ClearDictationConstants.normalizeAppleCleanupOutput(
                            response.content,
                            rawTranscript: trimmed,
                            cursorContext: cursorContext
                        )
                        guard !normalized.isEmpty else {
                            throw AppleOnDeviceCleanupError.recoverableFallback("On-device model returned empty text.")
                        }
                        let emailsJoined = ClearDictationConstants.normalizeUnjoinedSpokenEmails(
                            normalized,
                            rawTranscript: trimmed
                        )
                        let snapped = activeCandidates.isEmpty
                            ? emailsJoined
                            : LocalCleanupSpanRetriever.postDecodeSpellSnap(
                                output: emailsJoined,
                                rawTranscript: trimmed,
                                candidates: activeCandidates
                            )
                        let expanded = LocalCleanupPromptBuilder.expandUnexpandedSnippets(
                            in: snapped,
                            snippets: config.effectiveSnippets,
                            rawTranscript: trimmed
                        )
                        return config.style == .veryCasual
                            ? ClearDictationConstants.restoreSnippetURLCase(
                                in: ClearDictationConstants.applyVeryCasualStyle(expanded),
                                snippets: config.effectiveSnippets,
                                rawTranscript: trimmed
                            )
                            : expanded
                    }
                )
            }

            let instructions = buildInstructions(
                config: config,
                for: trimmed,
                cursorContext: cursorContext,
                candidates: candidates
            )
            do {
                return try await execute(instructions: instructions, activeCandidates: candidates)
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
                    || !config.effectiveCustomInstructions.isEmpty
                if isContextWindowExceeded(error), hasRemovableContext {
                    var trimmedConfig = config
                    trimmedConfig.vocabulary = [:]
                    trimmedConfig.customDictionaries = []
                    trimmedConfig.snippets = []
                    trimmedConfig.customInstructions = ""
                    trimmedConfig.customInstructionsEnabled = false
                    do {
                        return try await execute(
                            instructions: buildInstructions(
                                config: trimmedConfig,
                                for: trimmed,
                                cursorContext: cursorContext,
                                candidates: []
                            ),
                            activeCandidates: []
                        )
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch let retryError as AppleOnDeviceCleanupError {
                        throw retryError
                    } catch {
                        throw fallbackError(for: error)
                    }
                }
                // Guardrail violations, context window overflow, or decoding snags fall back cleanly
                // so the user never loses their dictated text.
                throw fallbackError(for: error)
            }
        }
        #endif

        throw AppleOnDeviceCleanupError.unavailable(.unsupportedPlatform)
    }

    #if canImport(FoundationModels)
    /// Apple localizes its error text, so map typed errors to fixed wording `fallbackReason` recognizes.
    @available(iOS 26.0, macOS 26.0, *)
    static func fallbackError(for error: Error) -> AppleOnDeviceCleanupError {
        if #available(iOS 27.0, macOS 27.0, *), let modelError = error as? LanguageModelError {
            switch modelError {
            case .guardrailViolation, .refusal:
                return .recoverableFallback(AppleOnDeviceCleanupError.guardrailDescription)
            case .timeout:
                return .recoverableFallback(AppleOnDeviceCleanupError.timeoutDescription)
            default:
                break
            }
        }
        #if os(macOS)
        if let genError = error as? LanguageModelSession.GenerationError {
            switch genError {
            case .guardrailViolation, .refusal:
                return .recoverableFallback(AppleOnDeviceCleanupError.guardrailDescription)
            default:
                break
            }
        }
        #endif
        return .recoverableFallback(error.localizedDescription)
    }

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

    /// Returns only snippets whose spoken trigger actually appears in `transcript` (alphanumeric-folded),
    /// preventing Apple's ~3B on-device model from hallucinating unrelated addresses/links into ordinary speech.
    /// When `transcript` is empty, preserves all snippets for static inspection callers.
    static func filterSnippetsMatchingTranscript(
        _ snippets: [String: String],
        transcript: String
    ) -> [String: String] {
        guard !snippets.isEmpty else { return [:] }
        guard !transcript.isEmpty else { return snippets }

        let foldedTranscript = alnumFolded(transcript)
        guard !foldedTranscript.isEmpty else { return [:] }

        return snippets.filter { trigger, _ in
            let foldedTrigger = alnumFolded(trigger)
            return !foldedTrigger.isEmpty && foldedTranscript.contains(foldedTrigger)
        }
    }

    private static func alnumFolded(_ text: String) -> String {
        LocalCleanupPromptBuilder.foldASCII(text)
            .lowercased()
            .unicodeScalars
            .filter { CharacterSet.alphanumerics.contains($0) }
            .reduce(into: "") { $0.unicodeScalars.append($1) }
    }

    private static func formatSnippetLines(
        _ snippets: [String: String],
        maxCharacters: Int
    ) -> String {
        guard !snippets.isEmpty, maxCharacters > 0 else { return "" }
        let sorted = snippets.sorted { lhs, rhs in
            lhs.key.localizedCaseInsensitiveCompare(rhs.key) == .orderedAscending
        }
        var lines: [String] = []
        var usedChars = 0
        for (trigger, expansion) in sorted {
            let safeTrigger = ClearDictationConstants.escapeDelimiterTags(
                trigger.trimmingCharacters(in: .whitespacesAndNewlines),
                tags: ClearDictationConstants.protectedDelimiterTags
            )
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
            guard !safeTrigger.isEmpty else { continue }

            let rawExpansion = ClearDictationConstants.escapeDelimiterTags(
                expansion.trimmingCharacters(in: .whitespacesAndNewlines),
                tags: ClearDictationConstants.protectedDelimiterTags
            )
            let safeExpansion: String
            if rawExpansion.contains("\n") || rawExpansion.contains("\r") {
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.withoutEscapingSlashes]
                if let data = try? encoder.encode(rawExpansion),
                   let encoded = String(data: data, encoding: .utf8)
                {
                    safeExpansion = encoded
                } else {
                    safeExpansion = rawExpansion
                }
            } else {
                safeExpansion = rawExpansion
            }
            let line = "- Replace \"\(safeTrigger)\" verbatim with: \(safeExpansion)"
            let added = line.count + (lines.isEmpty ? 0 : 1)
            if usedChars + added > maxCharacters {
                if line.count > maxCharacters { continue }
                break
            }
            lines.append(line)
            usedChars += added
        }
        return lines.joined(separator: "\n")
    }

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

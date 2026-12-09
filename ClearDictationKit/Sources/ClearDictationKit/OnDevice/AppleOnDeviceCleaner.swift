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
            "Device not eligible"
        case .appleIntelligenceNotEnabled:
            "Apple Intelligence is off"
        case .modelNotReady:
            "Downloading Apple model…"
        case .unsupportedPlatform:
            "Requires iOS 26+"
        }
    }

    public var detailMessage: String {
        switch self {
        case .available:
            "Uses Apple's ~3B on-device model with your Dictionary, Style, and Custom Instructions. Works 100% offline with no API key."
        case .deviceNotEligible:
            "This device does not support Apple Intelligence. Select OpenAI, Anthropic, or Google Gemini for cloud cleanup."
        case .appleIntelligenceNotEnabled:
            "Turn on Apple Intelligence in iOS Settings → Apple Intelligence & Siri to use on-device cleanup."
        case .modelNotReady:
            "iOS is still preparing the on-device Apple model. Connect to Wi-Fi and try again shortly."
        case .unsupportedPlatform:
            "Apple On-Device cleanup requires iOS 26 or later."
        }
    }
}

public enum AppleOnDeviceCleanupError: LocalizedError, Equatable, Sendable {
    case unavailable(AppleOnDeviceAvailability)
    case recoverableFallback(String)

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
    /// Conservative character cap for the dictionary block so instructions + dictionary + transcript
    /// + response stay comfortably inside Apple's 4,096-token context window.
    public static let maxDictionaryCharacters = 3_200

    public static func availability() -> AppleOnDeviceAvailability {
        #if canImport(FoundationModels)
        if #available(iOS 26.0, macOS 26.0, *) {
            let model = SystemLanguageModel(
                useCase: .general,
                guardrails: .permissiveContentTransformations
            )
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
        return .unsupportedPlatform
    }

    /// Builds compact instructions optimized for Apple's ~3B on-device model, injecting Style,
    /// Custom Instructions, and a token-budgeted Dictionary sorted by relevance to `rawTranscript`.
    public static func buildInstructions(
        config: DictationConfig,
        for rawTranscript: String = ""
    ) -> String {
        var sections: [String] = [ClearDictationConstants.appleOnDeviceSystemPrompt]

        var styleLines: [String] = []
        if let styleInstruction = config.style.instruction {
            styleLines.append(styleInstruction)
        }
        let custom = config.customInstructions.trimmingCharacters(in: .whitespacesAndNewlines)
        if !custom.isEmpty {
            styleLines.append(custom)
        }
        if !styleLines.isEmpty {
            sections.append("STYLE:\n" + styleLines.joined(separator: "\n"))
        }

        let dictionaryBlock = formatBudgetedDictionary(
            config.effectiveVocabulary,
            transcript: rawTranscript,
            maxCharacters: maxDictionaryCharacters
        )
        if !dictionaryBlock.isEmpty {
            sections.append("DICTIONARY (Target Spelling -> Context/Rule):\n" + dictionaryBlock)
        }

        return sections.joined(separator: "\n\n")
    }

    public static func clean(
        _ rawTranscript: String,
        config: DictationConfig
    ) async throws -> String {
        let trimmed = rawTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw DictationPipelineError.emptyTranscript
        }

        let currentAvailability = availability()
        guard currentAvailability.isAvailable else {
            throw AppleOnDeviceCleanupError.unavailable(currentAvailability)
        }

        #if canImport(FoundationModels)
        if #available(iOS 26.0, macOS 26.0, *) {
            let instructions = buildInstructions(config: config, for: trimmed)
            let prompt = "Edit this spoken dictation into the final message:\n\n\(trimmed)"
            let model = SystemLanguageModel(
                useCase: .general,
                guardrails: .permissiveContentTransformations
            )
            let session = LanguageModelSession(
                model: model,
                instructions: Instructions(instructions)
            )
            let options = GenerationOptions(samplingMode: .greedy)

            do {
                let response = try await session.respond(
                    to: Prompt(prompt),
                    generating: AppleCleanedDictation.self,
                    options: options
                )
                let cleaned = normalizeOutput(response.content.cleanedText, rawTranscript: trimmed)
                guard !cleaned.isEmpty else {
                    throw AppleOnDeviceCleanupError.recoverableFallback("On-device model returned empty text.")
                }
                return cleaned
            } catch let error as AppleOnDeviceCleanupError {
                throw error
            } catch {
                // Guardrail violations, context window overflow, or decoding snags fall back cleanly
                // so the user never loses their dictated text.
                throw AppleOnDeviceCleanupError.recoverableFallback(error.localizedDescription)
            }
        }
        #endif

        throw AppleOnDeviceCleanupError.unavailable(.unsupportedPlatform)
    }

    // MARK: - Helpers

    /// Formats dictionary entries compactly within `maxCharacters`, prioritizing entries that share
    /// words or 3-character prefixes with the raw transcript so large dictionaries still hit key terms.
    static func formatBudgetedDictionary(
        _ vocabulary: [String: String],
        transcript: String,
        maxCharacters: Int
    ) -> String {
        guard !vocabulary.isEmpty else { return "" }

        let loweredTranscript = transcript.lowercased()
        let transcriptWords = Set(
            loweredTranscript
                .split { !$0.isLetter && !$0.isNumber }
                .map(String.init)
                .filter { $0.count >= 2 }
        )

        let prioritized = vocabulary.sorted { lhs, rhs in
            let lhsScore = relevanceScore(term: lhs.key, rule: lhs.value, loweredTranscript: loweredTranscript, words: transcriptWords)
            let rhsScore = relevanceScore(term: rhs.key, rule: rhs.value, loweredTranscript: loweredTranscript, words: transcriptWords)
            if lhsScore != rhsScore {
                return lhsScore > rhsScore
            }
            return lhs.key.localizedCaseInsensitiveCompare(rhs.key) == .orderedAscending
        }

        var lines: [String] = []
        var usedChars = 0

        for (term, rule) in prioritized {
            let trimmedTerm = term.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedTerm.isEmpty else { continue }
            let trimmedRule = rule.trimmingCharacters(in: .whitespacesAndNewlines)
            let line = trimmedRule.isEmpty ? "- \(trimmedTerm)" : "- \(trimmedTerm): \(trimmedRule)"
            let added = line.count + (lines.isEmpty ? 0 : 1)
            if usedChars + added > maxCharacters, !lines.isEmpty {
                break
            }
            lines.append(line)
            usedChars += added
        }

        return lines.joined(separator: "\n")
    }

    private static func relevanceScore(
        term: String,
        rule: String,
        loweredTranscript: String,
        words: Set<String>
    ) -> Int {
        guard !loweredTranscript.isEmpty else { return 0 }
        var score = 0
        let loweredTerm = term.lowercased()
        if loweredTranscript.contains(loweredTerm) {
            score += 4
        }
        let termParts = loweredTerm.split { !$0.isLetter && !$0.isNumber }.map(String.init)
        for part in termParts where part.count >= 3 {
            let prefix = String(part.prefix(3))
            if words.contains(where: { $0.hasPrefix(prefix) }) {
                score += 2
            }
        }
        let ruleWords = rule.lowercased()
            .split { !$0.isLetter && !$0.isNumber }
            .map(String.init)
            .filter { $0.count >= 4 }
        for rw in ruleWords where words.contains(rw) {
            score += 2
        }
        return score
    }

    private static func normalizeOutput(_ candidate: String, rawTranscript: String) -> String {
        var text = OutputExtractor.extract(from: candidate).trimmingCharacters(in: .whitespacesAndNewlines)
        // Strip accidental surrounding double quotes added by a small model if the raw text wasn't quoted.
        if text.count >= 2,
           text.hasPrefix("\""),
           text.hasSuffix("\""),
           !rawTranscript.hasPrefix("\"") {
            text = String(text.dropFirst().dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return text
    }
}

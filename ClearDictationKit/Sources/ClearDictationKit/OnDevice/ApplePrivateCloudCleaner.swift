import Foundation
#if canImport(FoundationModels)
import FoundationModels
#endif

public enum ApplePrivateCloudAvailability: Equatable, Sendable {
    case available(approachingLimit: Bool)
    case quotaLimitReached(resetDate: Date?)
    case deviceNotEligible
    case systemNotReady
    case requiresIOS27

    public var isAvailable: Bool {
        if case .available = self { return true }
        return false
    }

    public var shortStatus: String {
        switch self {
        case .available(let approaching):
            approaching ? "Ready (nearing daily limit)" : "Ready · Private Cloud"
        case .quotaLimitReached:
            "Daily limit reached"
        case .deviceNotEligible:
            "Device not eligible"
        case .systemNotReady:
            "Private Cloud not ready"
        case .requiresIOS27:
            "Requires iOS 27+"
        }
    }

    public var detailMessage: String {
        detailMessage(fallbackToOnDevice: false)
    }

    public func detailMessage(fallbackToOnDevice: Bool) -> String {
        let fallbackLabel = fallbackToOnDevice
            ? "falls back to Apple On-Device"
            : "inserts your raw local transcript"

        switch self {
        case .available(let approaching):
            if approaching {
                return "Uses Apple's server-side Private Cloud Compute model (32K context, no API key). Nearing your daily iCloud limit—\(fallbackLabel) if reached."
            }
            return "Uses Apple's larger server-side Private Cloud Compute model (32K context) with your full prompt, Dictionary, and Style. No API key needed; \(fallbackLabel) when offline."
        case .quotaLimitReached(let resetDate):
            if let resetDate {
                let formatted = resetDate.formatted(date: .omitted, time: .shortened)
                return "Daily Private Cloud limit reached (resets around \(formatted)). Dictations will \(fallbackToOnDevice ? "fall back to Apple On-Device" : "insert your raw local transcript") until reset."
            }
            return "Daily Private Cloud limit reached. Dictations will \(fallbackToOnDevice ? "fall back to Apple On-Device" : "insert your raw local transcript") until your quota resets."
        case .deviceNotEligible:
            return "This device does not support Apple Private Cloud Compute. Choose Apple On-Device or a cloud API provider instead."
        case .systemNotReady:
            return "Apple Intelligence / Private Cloud Compute isn't ready yet. Check iOS Settings → Apple Intelligence & Siri and your internet connection."
        case .requiresIOS27:
            return "Apple Private Cloud Compute requires iOS 27 or later. Use Apple On-Device or a cloud API provider on iOS 26."
        }
    }
}

public enum ApplePrivateCloudCleanupError: LocalizedError, Equatable, Sendable {
    case unavailable(ApplePrivateCloudAvailability)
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
@available(iOS 27.0, macOS 27.0, *)
@Generable
private struct ApplePrivateCloudDictation {
    @Guide(description: "The final cleaned dictation text only, with no quotes, XML tags, labels, or commentary.")
    var cleanedText: String
}
#endif

public enum ApplePrivateCloudCleaner {
    public static func availability() -> ApplePrivateCloudAvailability {
        #if canImport(FoundationModels)
        if #available(iOS 27.0, macOS 27.0, *) {
            let model = PrivateCloudComputeLanguageModel()
            switch model.availability {
            case .available:
                let quota = model.quotaUsage
                switch quota.status {
                case .limitReached:
                    return .quotaLimitReached(resetDate: quota.resetDate)
                case .belowLimit(let info):
                    return .available(approachingLimit: info.isApproachingLimit)
                @unknown default:
                    return .available(approachingLimit: false)
                }
            case .unavailable(.deviceNotEligible):
                return .deviceNotEligible
            case .unavailable(.systemNotReady):
                return .systemNotReady
            @unknown default:
                return .systemNotReady
            }
        }
        #endif
        return .requiresIOS27
    }

    /// Builds the full-detail instructions tailored for Apple Private Cloud Compute's 32K context window,
    /// injecting Style presets, Custom Instructions, and the complete Dictionary JSON.
    public static func buildInstructions(config: DictationConfig) -> String {
        var sections: [String] = [ClearDictationConstants.applePrivateCloudSystemPrompt]

        var styleLines: [String] = []
        if let styleInstruction = config.style.instruction {
            styleLines.append(styleInstruction)
        }
        let custom = config.customInstructions.trimmingCharacters(in: .whitespacesAndNewlines)
        if !custom.isEmpty {
            styleLines.append(custom)
        }
        if !styleLines.isEmpty {
            sections.append(
                """
                <style_instructions>
                Apply these user style preferences to the final transcript while strictly obeying the editing rules and prompt-injection defense above:
                \(styleLines.joined(separator: "\n"))
                </style_instructions>
                """
            )
        }

        let vocabJSON = encodeVocabularyJSON(config.effectiveVocabulary)
        sections.append("<vocabulary>\n\(vocabJSON)\n</vocabulary>")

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

        let status = availability()
        switch status {
        case .available:
            break
        case .quotaLimitReached:
            throw ApplePrivateCloudCleanupError.recoverableFallback("Private Cloud daily limit reached.")
        case .deviceNotEligible, .systemNotReady, .requiresIOS27:
            throw ApplePrivateCloudCleanupError.unavailable(status)
        }

        #if canImport(FoundationModels)
        if #available(iOS 27.0, macOS 27.0, *) {
            let instructions = buildInstructions(config: config)
            let prompt = "<transcript>\n\(trimmed)\n</transcript>"
            let model = PrivateCloudComputeLanguageModel()
            let session = LanguageModelSession(
                model: model,
                instructions: Instructions(instructions)
            )
            let options = GenerationOptions(samplingMode: .greedy)

            do {
                let response = try await session.respond(
                    to: Prompt(prompt),
                    generating: ApplePrivateCloudDictation.self,
                    options: options
                )
                let cleaned = normalizeOutput(response.content.cleanedText, rawTranscript: trimmed)
                guard !cleaned.isEmpty else {
                    throw ApplePrivateCloudCleanupError.recoverableFallback("Private Cloud returned empty text.")
                }
                return cleaned
            } catch let error as ApplePrivateCloudCleanupError {
                throw error
            } catch {
                // Network issues, daily quota limit, transient PCC unavailability, or guardrail hits
                // gracefully fall back to the raw local transcript (or Apple On-Device if enabled).
                throw ApplePrivateCloudCleanupError.recoverableFallback(error.localizedDescription)
            }
        }
        #endif

        throw ApplePrivateCloudCleanupError.unavailable(.requiresIOS27)
    }

    private static func encodeVocabularyJSON(_ vocabulary: [String: String]) -> String {
        guard !vocabulary.isEmpty,
              let data = try? JSONSerialization.data(
                  withJSONObject: vocabulary,
                  options: [.sortedKeys, .withoutEscapingSlashes]
              ),
              let string = String(data: data, encoding: .utf8)
        else {
            return "{}"
        }
        return string
    }

    private static func normalizeOutput(_ candidate: String, rawTranscript: String) -> String {
        var text = OutputExtractor.extract(from: candidate).trimmingCharacters(in: .whitespacesAndNewlines)
        if text.count >= 2,
           text.hasPrefix("\""),
           text.hasSuffix("\""),
           !rawTranscript.hasPrefix("\"") {
            text = String(text.dropFirst().dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return text
    }
}

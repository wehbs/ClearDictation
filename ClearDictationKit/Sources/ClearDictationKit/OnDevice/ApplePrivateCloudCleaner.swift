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
            return "This device does not support Apple Private Cloud Compute. Choose a cloud API provider (OpenAI, Anthropic, or Google Gemini) instead."
        case .systemNotReady:
            return "Apple Intelligence / Private Cloud Compute isn't ready yet. Check iOS Settings → Apple Intelligence & Siri and your internet connection."
        case .requiresIOS27:
            return "Apple Private Cloud Compute requires iOS 27 or later."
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
            return availability(for: model)
        }
        #endif
        return .requiresIOS27
    }

    #if canImport(FoundationModels)
    @available(iOS 27.0, macOS 27.0, *)
    private static func availability(for model: PrivateCloudComputeLanguageModel) -> ApplePrivateCloudAvailability {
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

    /// Builds the full-detail instructions tailored for Apple Private Cloud Compute's 32K context window,
    /// injecting Style presets, Custom Instructions, and the complete Dictionary JSON.
    public static func buildInstructions(config: DictationConfig) -> String {
        var sections: [String] = [ClearDictationConstants.systemPrompt(for: .applePrivateCloud)]

        var styleLines: [String] = []
        if let styleInstruction = config.style.instruction {
            styleLines.append(styleInstruction)
        }
        let custom = ClearDictationConstants.escapeDelimiterTags(
            config.customInstructions.trimmingCharacters(in: .whitespacesAndNewlines),
            tags: ["style_instructions", "transcript", "vocabulary"]
        )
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

        let vocabJSON = ClearDictationConstants.encodeVocabularyJSON(config.effectiveVocabulary)
        sections.append("<vocabulary>\n\(vocabJSON)\n</vocabulary>")

        return sections.joined(separator: "\n\n")
    }

    public static func clean(
        _ rawTranscript: String,
        config: DictationConfig
    ) async throws -> String {
        try await cleanWithUsage(rawTranscript, config: config).text
    }

    public static func cleanWithUsage(
        _ rawTranscript: String,
        config: DictationConfig
    ) async throws -> (text: String, cachedTokens: Int?) {
        let trimmed = rawTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw DictationPipelineError.emptyTranscript
        }

        #if canImport(FoundationModels)
        if #available(iOS 27.0, macOS 27.0, *) {
            let model = PrivateCloudComputeLanguageModel()
            let status = availability(for: model)
            switch status {
            case .available:
                break
            case .quotaLimitReached:
                throw ApplePrivateCloudCleanupError.recoverableFallback("Private Cloud daily limit reached.")
            case .systemNotReady:
                throw ApplePrivateCloudCleanupError.recoverableFallback("Private Cloud is temporarily unavailable.")
            case .deviceNotEligible, .requiresIOS27:
                throw ApplePrivateCloudCleanupError.unavailable(status)
            }

            let instructions = buildInstructions(config: config)
            let escapedTranscript = ClearDictationConstants.escapeDelimiterTags(trimmed, tags: ["transcript"])
            let prompt = "<transcript>\n\(escapedTranscript)\n</transcript>"
            let session = LanguageModelSession(
                model: model,
                instructions: Instructions(instructions)
            )
            let maxResponseTokens = max(1024, trimmed.count * 2 + 256)
            let options = GenerationOptions(
                samplingMode: .greedy,
                maximumResponseTokens: maxResponseTokens
            )

            do {
                let response = try await session.respond(
                    to: Prompt(prompt),
                    generating: ApplePrivateCloudDictation.self,
                    options: options
                )
                let cleaned = ClearDictationConstants.normalizeAppleCleanupOutput(
                    response.content.cleanedText,
                    rawTranscript: trimmed
                )
                guard !cleaned.isEmpty else {
                    throw ApplePrivateCloudCleanupError.recoverableFallback("Private Cloud returned empty text.")
                }
                let cachedCount = response.usage.input.cachedTokenCount
                return (text: cleaned, cachedTokens: cachedCount > 0 ? cachedCount : nil)
            } catch is CancellationError {
                throw CancellationError()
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
}

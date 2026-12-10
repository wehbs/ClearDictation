import Foundation
import os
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

/// Pure single-slot prewarmed session cache with explicit deduplication and TTL rules.
/// Generic over `Session` so lifecycle invariants can be verified deterministically in unit tests.
struct SingleUsePrewarmCache<Session: Sendable>: Sendable {
    private struct Slot: Sendable {
        let instructions: String
        let session: Session
        let createdAt: ContinuousClock.Instant
    }

    private var slot: Slot?

    init() {}

    /// Returns `true` if a fresh prewarm should be initiated for `instructions`, or `false` if an
    /// unexpired unconsumed session with identical instructions is already cached within `reuseWindow`.
    func shouldPrewarm(
        for instructions: String,
        now: ContinuousClock.Instant,
        reuseWindow: Duration
    ) -> Bool {
        guard let existing = slot else { return true }
        guard existing.instructions == instructions else { return true }
        return existing.createdAt.duration(to: now) >= reuseWindow
    }

    mutating func store(
        session: Session,
        instructions: String,
        at now: ContinuousClock.Instant
    ) {
        slot = Slot(instructions: instructions, session: session, createdAt: now)
    }

    /// Consumes and returns the cached session if it matches `instructions` and is younger than `maxAge`.
    /// Always clears mismatched or expired slots so dictations never reuse a spent session or hold stale state.
    mutating func take(
        matching instructions: String,
        now: ContinuousClock.Instant,
        maxAge: Duration
    ) -> Session? {
        guard let existing = slot else { return nil }
        slot = nil
        guard existing.instructions == instructions else { return nil }
        guard existing.createdAt.duration(to: now) < maxAge else { return nil }
        return existing.session
    }

    mutating func clear() {
        slot = nil
    }
}

#if canImport(FoundationModels)
@available(iOS 27.0, macOS 27.0, *)
private final class PrewarmedPCCSessionStore: Sendable {
    static let shared = PrewarmedPCCSessionStore()

    /// Avoids duplicate burst prewarm calls when the user cancels and immediately restarts recording.
    static let prewarmReuseWindow: Duration = .seconds(20)
    /// Maximum age for consuming an unused prewarmed session.
    static let prewarmMaxAge: Duration = .seconds(90)

    let model = PrivateCloudComputeLanguageModel()
    private let cache = OSAllocatedUnfairLock(initialState: SingleUsePrewarmCache<LanguageModelSession>())

    func prewarm(instructions: String) {
        let now = ContinuousClock.now
        let needsPrewarm = cache.withLock {
            $0.shouldPrewarm(for: instructions, now: now, reuseWindow: Self.prewarmReuseWindow)
        }
        guard needsPrewarm else { return }

        let session = LanguageModelSession(
            model: model,
            instructions: Instructions(instructions)
        )
        session.prewarm(promptPrefix: Prompt("<transcript>\n"))
        cache.withLock {
            $0.store(session: session, instructions: instructions, at: ContinuousClock.now)
        }
    }

    func takeSession(matching instructions: String) -> LanguageModelSession? {
        let now = ContinuousClock.now
        return cache.withLock {
            $0.take(matching: instructions, now: now, maxAge: Self.prewarmMaxAge)
        }
    }

    func clear() {
        cache.withLock { $0.clear() }
    }
}
#endif

public enum ApplePrivateCloudCleaner {
    public static func availability() -> ApplePrivateCloudAvailability {
        #if canImport(FoundationModels)
        if #available(iOS 27.0, macOS 27.0, *) {
            return availability(for: PrewarmedPCCSessionStore.shared.model)
        }
        #endif
        return .requiresIOS27
    }

    /// Prewarms a single-use Private Cloud Compute session with the active instructions and
    /// `<transcript>\n` prompt prefix so server KV-cache prefill overlaps with speech capture.
    ///
    /// Call only when recording actually starts (not on passive keyboard appearance) to respect
    /// Apple's per-device burst rate limits.
    public static func prewarm(config: DictationConfig) {
        guard config.provider == .applePrivateCloud else { return }
        #if canImport(FoundationModels)
        if #available(iOS 27.0, macOS 27.0, *) {
            let store = PrewarmedPCCSessionStore.shared
            guard case .available = availability(for: store.model) else { return }
            let instructions = buildInstructions(config: config)
            store.prewarm(instructions: instructions)
        }
        #endif
    }

    /// Releases any cached prewarmed PCC session (e.g. on memory warning, teardown, or style change).
    public static func clearPrewarmedSession() {
        #if canImport(FoundationModels)
        if #available(iOS 27.0, macOS 27.0, *) {
            PrewarmedPCCSessionStore.shared.clear()
        }
        #endif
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
            let store = PrewarmedPCCSessionStore.shared
            let model = store.model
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
            let session = store.takeSession(matching: instructions) ?? LanguageModelSession(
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
                    options: options
                )
                let cleaned = ClearDictationConstants.normalizeAppleCleanupOutput(
                    response.content,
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

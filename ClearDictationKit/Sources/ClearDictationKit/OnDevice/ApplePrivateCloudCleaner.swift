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
            "Not supported on this device"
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
                return "Uses Apple Private Cloud Compute with your Dictionary and Style. Nearing your daily iCloud limit—\(fallbackLabel) if reached."
            }
            return "Uses Apple Private Cloud Compute with your Dictionary and Style. \(fallbackLabel.prefix(1).uppercased() + fallbackLabel.dropFirst()) when offline."
        case .quotaLimitReached(let resetDate):
            if let resetDate {
                let formatted = resetDate.formatted(date: .omitted, time: .shortened)
                return "Daily Private Cloud limit reached (resets around \(formatted)). Dictations will \(fallbackToOnDevice ? "fall back to Apple On-Device" : "insert your raw local transcript") until reset."
            }
            return "Daily Private Cloud limit reached. Dictations will \(fallbackToOnDevice ? "fall back to Apple On-Device" : "insert your raw local transcript") until your quota resets."
        case .deviceNotEligible:
            return "AI cleanup requires an Apple Intelligence–compatible device (iPhone 15 Pro or newer, or an Apple Silicon iPad). Clear Dictation still works on this device using raw on-device transcription."
        case .systemNotReady:
            return "Apple Intelligence / Private Cloud Compute isn't ready yet. Check iOS Settings → Apple Intelligence & Siri and your internet connection. Until then, Clear Dictation \(fallbackLabel)."
        case .requiresIOS27:
            return "Apple Private Cloud Compute requires iOS 27 or later. Clear Dictation still works using raw on-device transcription."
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
    /// Maximum age for consuming an unused prewarmed session (covers long 2-3 minute dictations).
    static let prewarmMaxAge: Duration = .seconds(180)

    let model = PrivateCloudComputeLanguageModel()
    private let cache = OSAllocatedUnfairLock(initialState: SingleUsePrewarmCache<LanguageModelSession>())
    private static let logger = Logger(subsystem: "wehbellc.ClearDictation", category: "PCC")

    func prewarm(instructions: String) {
        let now = ContinuousClock.now
        let needsPrewarm = cache.withLock {
            $0.shouldPrewarm(for: instructions, now: now, reuseWindow: Self.prewarmReuseWindow)
        }
        guard needsPrewarm else {
            Self.logger.debug("prewarm skipped (cached within reuse window)")
            return
        }

        let session = LanguageModelSession(
            model: model,
            instructions: Instructions(instructions)
        )
        session.prewarm(promptPrefix: Prompt("<transcript>\n"))
        cache.withLock {
            $0.store(session: session, instructions: instructions, at: ContinuousClock.now)
        }
        Self.logger.notice("prewarm issued (promptPrefix=<transcript>, instChars=\(instructions.count, privacy: .public))")
    }

    func takeSession(matching instructions: String) -> LanguageModelSession? {
        let now = ContinuousClock.now
        let session = cache.withLock {
            $0.take(matching: instructions, now: now, maxAge: Self.prewarmMaxAge)
        }
        Self.logger.notice("takeSession matched=\(session != nil, privacy: .public)")
        return session
    }

    func clear() {
        cache.withLock { $0.clear() }
    }
}
#endif

public enum ApplePrivateCloudCleaner {
    private static let logger = Logger(subsystem: "wehbellc.ClearDictation", category: "PCC")

    /// Starts passive network reachability monitoring so offline dictations skip Private Cloud in 0 ms.
    public static func startNetworkMonitoring() {
        CleanupNetworkMonitor.shared.startIfNeeded()
    }

    /// True only once `NWPathMonitor` has observed that the device has no satisfied network route.
    public static var isDefinitelyOffline: Bool {
        CleanupNetworkMonitor.shared.isDefinitelyOffline
    }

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
        guard !CleanupNetworkMonitor.shared.isDefinitelyOffline else { return }
        #if canImport(FoundationModels)
        if #available(iOS 27.0, macOS 27.0, *) {
            let store = PrewarmedPCCSessionStore.shared
            // Only skip prewarm for permanent ineligibility or exhausted quota; allow `.systemNotReady`
            // so a cold keyboard extension wake still kicks off XPC/enclave warmup cleanly.
            switch availability(for: store.model) {
            case .deviceNotEligible, .requiresIOS27, .quotaLimitReached:
                return
            case .systemNotReady:
                if AppleOnDeviceCleaner.availability() == .appleIntelligenceNotEnabled {
                    return
                }
            case .available:
                break
            }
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
            tags: ClearDictationConstants.protectedDelimiterTags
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

        let snippetsJSON = ClearDictationConstants.encodeSnippetsJSON(config.effectiveSnippets)
        if !snippetsJSON.isEmpty {
            sections.append("<snippets>\n\(snippetsJSON)\n</snippets>")
        }

        return sections.joined(separator: "\n\n")
    }

    public static func clean(
        _ rawTranscript: String,
        config: DictationConfig,
        cursorContext: CursorContext? = nil
    ) async throws -> String {
        try await cleanWithUsage(rawTranscript, config: config, cursorContext: cursorContext).text
    }

    /// Extracts a safe monotonic prefix from a cumulative `streamResponse` snapshot for live text insertion.
    /// Returns `nil` when the snapshot starts with a quote or XML wrapper that final normalization may strip,
    /// allowing the caller to buffer until completion instead of flickering wrapper characters into the host field.
    static func streamingStablePrefix(from rawSnapshot: String, rawTranscript: String) -> String? {
        let leadingTrimmed = rawSnapshot.drop(while: { $0.isWhitespace || $0.isNewline })
        guard let firstChar = leadingTrimmed.first else { return nil }
        let rawFirst = rawTranscript.drop(while: { $0.isWhitespace || $0.isNewline }).first
        let potentialWrapperChars: Set<Character> = ["\"", "“", "'", "‘", "<"]
        if potentialWrapperChars.contains(firstChar) && rawFirst != firstChar {
            return nil
        }

        // Hold back trailing whitespace/newlines until the next chunk confirms they are interior.
        var end = leadingTrimmed.endIndex
        while end > leadingTrimmed.startIndex {
            let prev = leadingTrimmed.index(before: end)
            if leadingTrimmed[prev].isWhitespace || leadingTrimmed[prev].isNewline {
                end = prev
            } else {
                break
            }
        }
        guard end > leadingTrimmed.startIndex else { return nil }

        // Hold back a trailing closing wrapper tag (or incomplete prefix like `</out`) so `</output>`
        // or `</transcript>` never streams verbatim into the host field before final normalization.
        var candidate = leadingTrimmed[..<end]
        if let lastOpen = candidate.lastIndex(of: "<") {
            let tail = candidate[lastOpen...].lowercased()
            let watchedTags = ["</output>", "<output>", "</transcript>", "<transcript>"]
            let matchesWatchedTail = watchedTags.contains { tag in
                tag.hasPrefix(tail) || tail.hasPrefix(tag)
            }
            if matchesWatchedTail && !rawTranscript.contains("<") {
                var trimmedEnd = lastOpen
                while trimmedEnd > candidate.startIndex {
                    let prev = candidate.index(before: trimmedEnd)
                    if candidate[prev].isWhitespace || candidate[prev].isNewline {
                        trimmedEnd = prev
                    } else {
                        break
                    }
                }
                guard trimmedEnd > candidate.startIndex else { return nil }
                candidate = candidate[..<trimmedEnd]
            }
        }

        return String(candidate)
    }

    public static func cleanWithUsage(
        _ rawTranscript: String,
        config: DictationConfig,
        cursorContext: CursorContext? = nil
    ) async throws -> (text: String, cachedTokens: Int?) {
        try await cleanStreaming(rawTranscript, config: config, cursorContext: cursorContext, onPartialText: nil)
    }

    public static func cleanStreaming(
        _ rawTranscript: String,
        config: DictationConfig,
        cursorContext: CursorContext? = nil,
        onPartialText: (@Sendable (String) -> Void)?
    ) async throws -> (text: String, cachedTokens: Int?) {
        let trimmed = rawTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw DictationPipelineError.emptyTranscript
        }

        #if canImport(FoundationModels)
        if #available(iOS 27.0, macOS 27.0, *) {
            if CleanupNetworkMonitor.shared.isDefinitelyOffline {
                Self.logger.notice("cleanStreaming skipped: device offline")
                throw ApplePrivateCloudCleanupError.recoverableFallback("No internet connection.")
            }

            let store = PrewarmedPCCSessionStore.shared
            let status = availability(for: store.model)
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
            let prompt = ClearDictationConstants.formatUserPrompt(
                transcript: trimmed,
                cursorContext: cursorContext
            )
            let maxResponseTokens = max(1024, trimmed.count * 2 + 256)
            let timeoutPolicy = CleanupStreamTimeoutPolicy.privateCloud(transcriptLength: trimmed.count)

            do {
                let (rawContent, cachedCount): (String, Int) = try await CleanupTimeoutRace.run(
                    policy: timeoutPolicy,
                    timeoutError: { reason in
                        store.clear()
                        Self.logger.warning("PCC timeout (\(reason.description, privacy: .public)); falling back")
                        return ApplePrivateCloudCleanupError.recoverableFallback(reason.description)
                    },
                    operation: { progress in
                        let session = store.takeSession(matching: instructions) ?? LanguageModelSession(
                            model: store.model,
                            instructions: Instructions(instructions)
                        )
                        let options = GenerationOptions(
                            samplingMode: .greedy,
                            maximumResponseTokens: maxResponseTokens
                        )

                        var canStreamLive = onPartialText != nil
                        var sawFirstNonEmpty = false
                        var lastEmitted = ""
                        var latestRaw = ""
                        var lastRawUTF8Length = 0
                        var latestUsage: LanguageModelSession.Usage?

                        // Always stream so both live keyboard insertion and batch callers get tight
                        // first-token (~3.0–4.0 s) and mid-stream stall (2.0 s) timeout protection.
                        let responseStream = session.streamResponse(
                            to: Prompt(prompt),
                            options: options
                        )
                        for try await snapshot in responseStream {
                            try Task.checkCancellation()
                            if progress.isFinished { break }

                            let content = snapshot.content
                            latestRaw = content
                            latestUsage = snapshot.usage

                            // Only reset the stall timer once real bytes arrive (O(1) and catches NFD combining scalars).
                            let utf8Length = content.utf8.count
                            if utf8Length > lastRawUTF8Length {
                                lastRawUTF8Length = utf8Length
                                progress.noteProgress()
                            }

                            guard canStreamLive, let onPartialText, !progress.isFinished else { continue }

                            let hasNonWhitespace = content.contains { !$0.isWhitespace && !$0.isNewline }
                            guard hasNonWhitespace else { continue }

                            if let stable = streamingStablePrefix(from: content, rawTranscript: trimmed) {
                                sawFirstNonEmpty = true
                                if stable.utf8.count > lastEmitted.utf8.count && stable.hasPrefix(lastEmitted) {
                                    lastEmitted = stable
                                    if !progress.isFinished {
                                        onPartialText(stable)
                                    }
                                }
                            } else if !sawFirstNonEmpty {
                                // Output started with a quote/XML wrapper — buffer cleanly until stream finishes.
                                canStreamLive = false
                            }
                        }

                        return (latestRaw, latestUsage?.input.cachedTokenCount ?? 0)
                    }
                )

                let cleaned = ClearDictationConstants.normalizeAppleCleanupOutput(
                    rawContent,
                    rawTranscript: trimmed
                )
                guard !cleaned.isEmpty else {
                    throw ApplePrivateCloudCleanupError.recoverableFallback("Private Cloud returned empty text.")
                }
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

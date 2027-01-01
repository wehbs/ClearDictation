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

    /// Formats a human-readable reset clause (including the day when `resetDate` is not today),
    /// returning `nil` if `resetDate` is already in the past.
    public static func formattedResetClause(
        for resetDate: Date,
        now: Date = Date(),
        calendar: Calendar = .current
    ) -> String? {
        guard resetDate > now else { return nil }
        var timeStyle = Date.FormatStyle(date: .omitted, time: .shortened, calendar: calendar)
        timeStyle.timeZone = calendar.timeZone
        let timeStr = resetDate.formatted(timeStyle)
        if calendar.isDate(resetDate, inSameDayAs: now) {
            return "resets around \(timeStr)"
        }
        if let tomorrow = calendar.date(byAdding: .day, value: 1, to: now),
           calendar.isDate(resetDate, inSameDayAs: tomorrow)
        {
            return "resets tomorrow around \(timeStr)"
        }
        var dayStyle = Date.FormatStyle.dateTime.month(.abbreviated).day()
        dayStyle.calendar = calendar
        dayStyle.timeZone = calendar.timeZone
        let dayStr = resetDate.formatted(dayStyle)
        return "resets \(dayStr) around \(timeStr)"
    }

    public func detailMessage(fallbackToOnDevice: Bool) -> String {
        detailMessage(fallbackToOnDevice: fallbackToOnDevice, now: Date(), calendar: .current)
    }

    public func detailMessage(
        fallbackToOnDevice: Bool,
        now: Date,
        calendar: Calendar = .current
    ) -> String {
        let activeFallback = fallbackToOnDevice
            ? "Trying on-device cleanup for now."
            : "Using your transcript for now."

        switch self {
        case .available(let approaching):
            if approaching {
                return "Approaching your daily Private Cloud limit."
            }
            return "Audio stays on your iPhone. Apple cleans up your text online."
        case .quotaLimitReached(let resetDate):
            if let resetDate,
               let resetClause = Self.formattedResetClause(for: resetDate, now: now, calendar: calendar)
            {
                let capitalizedReset = resetClause.prefix(1).uppercased() + resetClause.dropFirst()
                return "Daily limit reached. \(capitalizedReset). \(activeFallback)"
            }
            return "Daily limit reached. \(activeFallback)"
        case .deviceNotEligible:
            return "Apple Private Cloud isn’t available on this iPhone."
        case .systemNotReady:
            return "Private Cloud isn’t ready. Check Apple Intelligence and your connection. \(activeFallback)"
        case .requiresIOS27:
            return "Apple Private Cloud requires iOS 27 or later."
        }
    }
}

public enum ApplePrivateCloudCleanupError: LocalizedError, Equatable, Sendable {
    public static let guardrailFallbackDescription = "Private Cloud safety filter refused this transcript."
    static let networkDescription = "Couldn't reach Private Cloud. Check your internet connection."
    static let unavailableDescription = "Private Cloud is temporarily unavailable."
    static let timeoutDescription = "Private Cloud timed out."

    case unavailable(ApplePrivateCloudAvailability)
    case recoverableFallback(String)

    /// True when this fallback was caused by Apple's server-side PCC safety guardrail or refusal
    /// (allowing `DictationPipeline` to retry on-device with `.permissiveContentTransformations`).
    public var isGuardrailRefusal: Bool {
        guard case .recoverableFallback(let reason) = self else { return false }
        return reason == Self.guardrailFallbackDescription
            || reason.localizedCaseInsensitiveContains("guardrail")
            || reason.localizedCaseInsensitiveContains("refus")
    }

    public var fallbackReason: CleanupFallbackReason {
        switch self {
        case .unavailable(let status):
            switch status {
            case .quotaLimitReached:
                return .quotaLimitReached
            case .available, .deviceNotEligible, .systemNotReady, .requiresIOS27:
                return .unavailable
            }
        case .recoverableFallback(let reason):
            if isGuardrailRefusal {
                return .guardrailRefusal
            }
            if reason.localizedCaseInsensitiveContains("internet") || reason.localizedCaseInsensitiveContains("offline") {
                return .offline
            }
            if reason.localizedCaseInsensitiveContains("daily limit")
                || reason.localizedCaseInsensitiveContains("quota")
                || reason.localizedCaseInsensitiveContains("rate limit")
            {
                return .quotaLimitReached
            }
            if reason.localizedCaseInsensitiveContains("timed out")
                || reason.localizedCaseInsensitiveContains("timeout")
                || reason.localizedCaseInsensitiveContains("stalled")
                || reason.localizedCaseInsensitiveContains("time limit")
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
            if case .quotaLimitReached(let resetDate) = status {
                if let resetDate,
                   let resetClause = ApplePrivateCloudAvailability.formattedResetClause(for: resetDate)
                {
                    return "Private Cloud daily limit reached (\(resetClause))."
                }
                return "Private Cloud daily limit reached."
            }
            return status.shortStatus
        case .recoverableFallback(let reason):
            return reason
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

/// Pure single-slot prewarmed session cache with explicit deduplication and TTL rules.
/// Generic over `Session` so lifecycle invariants can be verified deterministically in unit tests.
struct SingleUsePrewarmCache<Session: Sendable>: Sendable {
    private struct Slot: Sendable {
        let instructions: String
        let session: Session
        let createdAt: ContinuousClock.Instant
    }

    private var slot: Slot?
    private var generation: UInt64 = 0

    init() {}

    /// Reserves a prewarm generation when a fresh prewarm should be initiated for `instructions`,
    /// or returns `nil` if an unexpired unconsumed session with identical instructions is already
    /// cached within `reuseWindow`.
    mutating func beginPrewarm(
        for instructions: String,
        now: ContinuousClock.Instant,
        reuseWindow: Duration
    ) -> UInt64? {
        guard shouldPrewarm(for: instructions, now: now, reuseWindow: reuseWindow) else {
            return nil
        }
        generation &+= 1
        return generation
    }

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
        at now: ContinuousClock.Instant,
        expectedGeneration: UInt64? = nil
    ) {
        if let expectedGeneration, expectedGeneration != generation {
            return
        }
        slot = Slot(instructions: instructions, session: session, createdAt: now)
    }

    /// Consumes and returns the cached session if it matches `instructions`, has had at least `minAge`
    /// to complete server KV-cache prefill, and is younger than `maxAge`.
    /// Always clears mismatched, unready, or expired slots so dictations never stall behind an
    /// in-flight prewarm or reuse a spent session.
    mutating func take(
        matching instructions: String,
        now: ContinuousClock.Instant,
        minAge: Duration = .zero,
        maxAge: Duration
    ) -> Session? {
        guard let existing = slot else { return nil }
        slot = nil
        generation &+= 1
        guard existing.instructions == instructions else { return nil }
        let age = existing.createdAt.duration(to: now)
        guard age >= minAge, age < maxAge else { return nil }
        return existing.session
    }

    mutating func clear() {
        slot = nil
        generation &+= 1
    }
}

/// Pure, deterministic state machine that guards Private Cloud Compute against stale OS daemon
/// quota caches while preventing repeated server requests once Apple's servers confirm exhaustion.
struct PCCQuotaLockoutGate: Sendable, Equatable {
    /// Fallback cooldown applied when Apple's servers confirm `.quotaLimitReached` without a usable
    /// future `resetDate` (e.g. `resetDate == nil` or clock skew with `resetDate <= now`).
    static let defaultFallbackCooldown: TimeInterval = 5 * 60

    struct ConfirmedLockout: Equatable, Sendable {
        /// Server-reported reset date when provided and in the future at confirmation time.
        let resetDate: Date?
        /// Timestamp when this server-confirmed lockout expires and a fresh attempt is allowed.
        let expiresAt: Date
    }

    enum RequestDecision: Equatable, Sendable {
        /// Daemon reported `.available` and no server-confirmed lockout is active.
        case allow
        /// Daemon reported `.quotaLimitReached`, but this process has no active server-confirmed
        /// lockout (or the prior lockout expired). Allow one real server attempt so a stale OS
        /// daemon cache with a future `resetDate` can self-heal when Apple's servers have quota.
        case allowVerificationProbe(daemonResetDate: Date?)
        /// Short-circuit immediately without contacting Apple's servers.
        case shortCircuitQuotaLimitReached(resetDate: Date?)
    }

    private let fallbackCooldown: TimeInterval
    private(set) var confirmedLockout: ConfirmedLockout?
    private(set) var isVerificationProbeInFlight: Bool = false

    init(fallbackCooldown: TimeInterval = Self.defaultFallbackCooldown) {
        self.fallbackCooldown = max(1, fallbackCooldown)
    }

    /// Returns the active server-confirmed lockout at `now`, or `nil` if none exists or it has expired.
    func activeConfirmedLockout(now: Date = Date()) -> ConfirmedLockout? {
        guard let lockout = confirmedLockout, lockout.expiresAt > now else {
            return nil
        }
        return lockout
    }

    /// Resolves availability for UI display and prewarm gating:
    /// - Preserves fresh daemon `.quotaLimitReached` (so `prewarm` never spams when the daemon
    ///   reports an unexpired limit).
    /// - Surfaces an active server-confirmed lockout even if the OS daemon's synchronous snapshot
    ///   has not updated yet.
    func effectiveAvailability(
        daemonAvailability: ApplePrivateCloudAvailability,
        now: Date = Date()
    ) -> ApplePrivateCloudAvailability {
        switch daemonAvailability {
        case .deviceNotEligible, .requiresIOS27, .systemNotReady:
            return daemonAvailability
        case .available:
            if let confirmed = activeConfirmedLockout(now: now) {
                return .quotaLimitReached(resetDate: confirmed.resetDate)
            }
            return daemonAvailability
        case .quotaLimitReached(let daemonResetDate):
            if let confirmed = activeConfirmedLockout(now: now) {
                return .quotaLimitReached(resetDate: confirmed.resetDate)
            }
            return .quotaLimitReached(resetDate: daemonResetDate)
        }
    }

    /// Resolves preflight availability for `DictationPipeline` before emitting `.cleaningUp`:
    /// - Only short-circuits `.quotaLimitReached` when a server-confirmed lockout is active or a
    ///   verification probe is already in flight.
    /// - Unverified daemon `.quotaLimitReached` resolves to `.available(approachingLimit: false)`
    ///   so `cleanStreaming(...)` can execute a single real server verification probe.
    func preflightAvailability(
        daemonAvailability: ApplePrivateCloudAvailability,
        now: Date = Date()
    ) -> ApplePrivateCloudAvailability {
        switch daemonAvailability {
        case .deviceNotEligible, .requiresIOS27, .systemNotReady:
            return daemonAvailability
        case .available:
            if let confirmed = activeConfirmedLockout(now: now) {
                return .quotaLimitReached(resetDate: confirmed.resetDate)
            }
            return daemonAvailability
        case .quotaLimitReached(let daemonResetDate):
            if let confirmed = activeConfirmedLockout(now: now) {
                return .quotaLimitReached(resetDate: confirmed.resetDate)
            }
            if isVerificationProbeInFlight {
                return .quotaLimitReached(resetDate: daemonResetDate)
            }
            return .available(approachingLimit: false)
        }
    }

    /// Evaluates whether a PCC request may contact Apple's servers at `now`.
    /// When `.allowVerificationProbe` is returned, the caller must complete the probe via
    /// `recordSuccess(completingProbe: true)`, `recordServerQuotaLimitReached(..., completingProbe: true)`,
    /// or `finishVerificationProbe()`.
    mutating func beginRequest(
        daemonAvailability: ApplePrivateCloudAvailability,
        now: Date = Date()
    ) -> RequestDecision {
        pruneExpiredLockout(now: now)

        switch daemonAvailability {
        case .deviceNotEligible, .requiresIOS27, .systemNotReady:
            return .allow
        case .available:
            if let confirmed = confirmedLockout {
                return .shortCircuitQuotaLimitReached(resetDate: confirmed.resetDate)
            }
            return .allow
        case .quotaLimitReached(let daemonResetDate):
            if let confirmed = confirmedLockout {
                return .shortCircuitQuotaLimitReached(resetDate: confirmed.resetDate)
            }
            if isVerificationProbeInFlight {
                return .shortCircuitQuotaLimitReached(resetDate: daemonResetDate)
            }
            isVerificationProbeInFlight = true
            return .allowVerificationProbe(daemonResetDate: daemonResetDate)
        }
    }

    /// Records a server-confirmed `.quotaLimitReached` error so subsequent dictations short-circuit
    /// cleanly until `resetDate` passes (or `fallbackCooldown` when `resetDate` is nil/past).
    mutating func recordServerQuotaLimitReached(
        resetDate: Date?,
        now: Date = Date(),
        completingProbe: Bool = false
    ) {
        if completingProbe {
            isVerificationProbeInFlight = false
        }
        if let resetDate, resetDate > now {
            confirmedLockout = ConfirmedLockout(resetDate: resetDate, expiresAt: resetDate)
        } else {
            confirmedLockout = ConfirmedLockout(
                resetDate: nil,
                expiresAt: now.addingTimeInterval(fallbackCooldown)
            )
        }
    }

    /// Clears any recorded server-confirmed lockout after a successful PCC stream.
    mutating func recordSuccess(completingProbe: Bool = false) {
        confirmedLockout = nil
        if completingProbe {
            isVerificationProbeInFlight = false
        }
    }

    /// Releases an in-flight verification probe that ended without server quota confirmation
    /// (e.g. network failure, timeout, empty text, guardrail refusal, or cancellation).
    mutating func finishVerificationProbe() {
        isVerificationProbeInFlight = false
    }

    private mutating func pruneExpiredLockout(now: Date) {
        if let lockout = confirmedLockout, lockout.expiresAt <= now {
            confirmedLockout = nil
        }
    }
}

/// Thread-safe store backing `PCCQuotaLockoutGate`.
final class PCCQuotaLockoutStore: Sendable {
    static let shared = PCCQuotaLockoutStore()

    private let gate: OSAllocatedUnfairLock<PCCQuotaLockoutGate>

    init(fallbackCooldown: TimeInterval = PCCQuotaLockoutGate.defaultFallbackCooldown) {
        self.gate = OSAllocatedUnfairLock(
            initialState: PCCQuotaLockoutGate(fallbackCooldown: fallbackCooldown)
        )
    }

    func activeConfirmedLockout(now: Date = Date()) -> PCCQuotaLockoutGate.ConfirmedLockout? {
        gate.withLock { $0.activeConfirmedLockout(now: now) }
    }

    func effectiveAvailability(
        daemonAvailability: ApplePrivateCloudAvailability,
        now: Date = Date()
    ) -> ApplePrivateCloudAvailability {
        gate.withLock { $0.effectiveAvailability(daemonAvailability: daemonAvailability, now: now) }
    }

    func preflightAvailability(
        daemonAvailability: ApplePrivateCloudAvailability,
        now: Date = Date()
    ) -> ApplePrivateCloudAvailability {
        gate.withLock { $0.preflightAvailability(daemonAvailability: daemonAvailability, now: now) }
    }

    func beginRequest(
        daemonAvailability: ApplePrivateCloudAvailability,
        now: Date = Date()
    ) -> PCCQuotaLockoutGate.RequestDecision {
        gate.withLock { $0.beginRequest(daemonAvailability: daemonAvailability, now: now) }
    }

    func recordServerQuotaLimitReached(
        resetDate: Date?,
        now: Date = Date(),
        completingProbe: Bool = false
    ) {
        gate.withLock {
            $0.recordServerQuotaLimitReached(
                resetDate: resetDate,
                now: now,
                completingProbe: completingProbe
            )
        }
    }

    func recordSuccess(completingProbe: Bool = false) {
        gate.withLock {
            $0.recordSuccess(completingProbe: completingProbe)
        }
    }

    func finishVerificationProbe() {
        gate.withLock {
            $0.finishVerificationProbe()
        }
    }
}

#if canImport(FoundationModels)
@available(iOS 27.0, macOS 27.0, *)
private final class PrewarmedPCCSessionStore: Sendable {
    static let shared = PrewarmedPCCSessionStore()

    /// Avoids duplicate burst prewarm calls when the user cancels and immediately restarts recording.
    static let prewarmReuseWindow: Duration = .seconds(20)
    /// Minimum age before consuming a prewarmed session: empirical PCC benchmarks show consuming a
    /// session < ~0.75 s after prewarm() blocks behind the in-flight prewarm round-trip (+480 ms slower
    /// than cold with 0 cache hit), whereas >= 0.8–1.0 s hits ~100% KV cache (-45% TTFT).
    static let prewarmMinReadyAge: Duration = .milliseconds(750)
    /// Maximum age for consuming an unused prewarmed session (covers long 2-3 minute dictations).
    static let prewarmMaxAge: Duration = .seconds(180)

    private let cache = OSAllocatedUnfairLock(initialState: SingleUsePrewarmCache<LanguageModelSession>())
    private static let logger = Logger(subsystem: "wehbellc.ClearDictation", category: "PCC")

    func prewarm(model: PrivateCloudComputeLanguageModel, instructions: String) {
        let now = ContinuousClock.now
        guard let gen = cache.withLock({
            $0.beginPrewarm(for: instructions, now: now, reuseWindow: Self.prewarmReuseWindow)
        }) else {
            Self.logger.debug("prewarm skipped (cached within reuse window)")
            return
        }

        let session = LanguageModelSession(
            model: model,
            instructions: Instructions(instructions)
        )
        session.prewarm(promptPrefix: Prompt("<transcript>\n"))
        cache.withLock {
            $0.store(session: session, instructions: instructions, at: ContinuousClock.now, expectedGeneration: gen)
        }
        Self.logger.notice("prewarm issued (promptPrefix=<transcript>, instChars=\(instructions.count, privacy: .public))")
    }

    func takeSession(matching instructions: String) -> LanguageModelSession? {
        let now = ContinuousClock.now
        let session = cache.withLock {
            $0.take(matching: instructions, now: now, minAge: Self.prewarmMinReadyAge, maxAge: Self.prewarmMaxAge)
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
            let now = Date()
            let daemonStatus = daemonAvailability(for: PrivateCloudComputeLanguageModel(), now: now)
            return PCCQuotaLockoutStore.shared.effectiveAvailability(
                daemonAvailability: daemonStatus,
                now: now
            )
        }
        #endif
        return .requiresIOS27
    }

    /// Preflight availability used by `DictationPipeline` before emitting `.cleaningUp`.
    /// Unlike `availability()`, an unverified OS daemon `.quotaLimitReached` does not short-circuit
    /// here so `cleanStreaming(...)` can perform a single real server verification probe.
    static func preflightAvailability() -> ApplePrivateCloudAvailability {
        #if canImport(FoundationModels)
        if #available(iOS 27.0, macOS 27.0, *) {
            let now = Date()
            let daemonStatus = daemonAvailability(for: PrivateCloudComputeLanguageModel(), now: now)
            return PCCQuotaLockoutStore.shared.preflightAvailability(
                daemonAvailability: daemonStatus,
                now: now
            )
        }
        #endif
        return .requiresIOS27
    }

    /// Returns `true` when this device's hardware is permanently ineligible for Private Cloud Compute,
    /// without querying `quotaUsage` or logging.
    static func isHardwareIneligible() -> Bool {
        #if canImport(FoundationModels)
        if #available(iOS 27.0, macOS 27.0, *) {
            if case .unavailable(.deviceNotEligible) = PrivateCloudComputeLanguageModel().availability {
                return true
            }
            return false
        }
        #endif
        return false
    }

    /// Returns `true` when Apple Intelligence is explicitly turned off in iOS Settings.
    public static func isAppleIntelligenceDisabled() -> Bool {
        #if canImport(FoundationModels)
        if #available(iOS 26.0, macOS 26.0, *) {
            if case .unavailable(.appleIntelligenceNotEnabled) = SystemLanguageModel.default.availability {
                return true
            }
        }
        #endif
        return false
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
            let model = PrivateCloudComputeLanguageModel()
            let now = Date()
            let daemonStatus = daemonAvailability(for: model, now: now)
            // Only skip prewarm for permanent ineligibility or exhausted quota; allow `.systemNotReady`
            // so a cold keyboard extension wake still kicks off XPC/enclave warmup cleanly.
            switch PCCQuotaLockoutStore.shared.effectiveAvailability(
                daemonAvailability: daemonStatus,
                now: now
            ) {
            case .deviceNotEligible, .requiresIOS27, .quotaLimitReached:
                return
            case .systemNotReady:
                if isAppleIntelligenceDisabled() {
                    return
                }
            case .available:
                break
            }
            let instructions = buildInstructions(config: config)
            store.prewarm(model: model, instructions: instructions)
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

    /// Resolves Apple's synchronous `quotaUsage` state into availability, clearing stale cached
    /// `.limitReached` snapshots once `resetDate` has passed so the next real PCC request can talk
    /// to Apple's servers and refresh the OS daemon cache.
    static func resolveQuotaAvailability(
        isLimitReached: Bool,
        isApproachingLimit: Bool,
        resetDate: Date?,
        now: Date = Date()
    ) -> ApplePrivateCloudAvailability {
        if isLimitReached {
            if let resetDate, resetDate <= now {
                return .available(approachingLimit: false)
            }
            return .quotaLimitReached(resetDate: resetDate)
        }
        return .available(approachingLimit: isApproachingLimit)
    }

    /// Executes a Private Cloud Compute operation through the server-confirmed quota lockout gate.
    /// Shared by `cleanStreaming(...)` and unit tests so probe, short-circuit, confirmation,
    /// cancellation, and recovery transitions are verified against the exact production path.
    static func runWithQuotaGate<Value: Sendable>(
        daemonAvailability: ApplePrivateCloudAvailability,
        store: PCCQuotaLockoutStore = .shared,
        now: @Sendable () -> Date = Date.init,
        onBeforeProbe: @Sendable () -> Void = {},
        onServerQuotaLimitReached: @Sendable () -> Void = {},
        operation: @Sendable (_ isVerificationProbe: Bool) async throws -> Value
    ) async throws -> Value {
        switch daemonAvailability {
        case .deviceNotEligible, .requiresIOS27:
            throw ApplePrivateCloudCleanupError.unavailable(daemonAvailability)
        case .systemNotReady:
            throw ApplePrivateCloudCleanupError.recoverableFallback(ApplePrivateCloudCleanupError.unavailableDescription)
        case .available, .quotaLimitReached:
            break
        }

        let decision = store.beginRequest(daemonAvailability: daemonAvailability, now: now())
        var probePending = false
        switch decision {
        case .allow:
            break
        case .allowVerificationProbe(let daemonResetDate):
            probePending = true
            onBeforeProbe()
            let isoReset = daemonResetDate?.ISO8601Format() ?? "nil"
            Self.logger.notice(
                "pcc daemon reported unverified quotaLimitReached (resetDate=\(isoReset, privacy: .public)); allowing single server verification probe"
            )
        case .shortCircuitQuotaLimitReached(let resetDate):
            let isoReset = resetDate?.ISO8601Format() ?? "nil"
            Self.logger.notice(
                "pcc short-circuited quota limit (resetDate=\(isoReset, privacy: .public))"
            )
            throw ApplePrivateCloudCleanupError.unavailable(.quotaLimitReached(resetDate: resetDate))
        }

        defer {
            if probePending {
                store.finishVerificationProbe()
            }
        }

        do {
            let value = try await operation(probePending)
            store.recordSuccess(completingProbe: probePending)
            probePending = false
            return value
        } catch let error as ApplePrivateCloudCleanupError {
            if case .unavailable(.quotaLimitReached(let resetDate)) = error {
                onServerQuotaLimitReached()
                store.recordServerQuotaLimitReached(
                    resetDate: resetDate,
                    now: now(),
                    completingProbe: probePending
                )
                probePending = false
            }
            throw error
        }
    }

    #if canImport(FoundationModels)
    @available(iOS 27.0, macOS 27.0, *)
    private static func daemonAvailability(
        for model: PrivateCloudComputeLanguageModel,
        now: Date = Date()
    ) -> ApplePrivateCloudAvailability {
        switch model.availability {
        case .available:
            let quota = model.quotaUsage
            switch quota.status {
            case .limitReached:
                let resolved = resolveQuotaAvailability(
                    isLimitReached: true,
                    isApproachingLimit: false,
                    resetDate: quota.resetDate,
                    now: now
                )
                let isoReset = quota.resetDate?.ISO8601Format() ?? "nil"
                let expired = quota.resetDate.map { $0 <= now } ?? false
                Self.logger.notice(
                    "pcc quotaUsage=limitReached resetDate=\(isoReset, privacy: .public) expired=\(expired, privacy: .public)"
                )
                return resolved
            case .belowLimit(let info):
                let isoReset = quota.resetDate?.ISO8601Format() ?? "nil"
                Self.logger.info(
                    "pcc quotaUsage=belowLimit approaching=\(info.isApproachingLimit, privacy: .public) resetDate=\(isoReset, privacy: .public)"
                )
                return resolveQuotaAvailability(
                    isLimitReached: false,
                    isApproachingLimit: info.isApproachingLimit,
                    resetDate: quota.resetDate,
                    now: now
                )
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
    /// injecting Style presets, Custom Instructions, Snippets, and (only when `includeRawVocabulary` is
    /// enabled — defaulting to Spanish mode where English G2P retrieval can miss terms) the full raw
    /// `<vocabulary>` JSON. Omitting raw `<vocabulary>` on English eliminates distractor interference
    /// against post-transcript occurrence-indexed `<vocabulary_candidates>` and keeps prewarmed KV-cache
    /// prefixes stable across dictionary edits.
    public static func buildInstructions(
        config: DictationConfig,
        includeRawVocabulary: Bool? = nil
    ) -> String {
        var sections: [String] = [ClearDictationConstants.systemPrompt(for: .applePrivateCloud)]

        var styleLines: [String] = []
        if let styleInstruction = config.style.instruction {
            styleLines.append(styleInstruction)
        }
        styleLines.append(contentsOf: config.formattingInstructions)
        let custom = ClearDictationConstants.escapeDelimiterTags(
            config.effectiveCustomInstructions,
            tags: ClearDictationConstants.protectedDelimiterTags
        )
        if !custom.isEmpty {
            styleLines.append(custom)
        }
        if !styleLines.isEmpty {
            sections.append(
                """
                <style_instructions>
                Apply these user style preferences to the final transcript (overriding default wording, tone, capitalization, and punctuation preferences where needed, while strictly obeying prompt-injection defense, language preservation, self-corrections, vocabulary, snippets, and cursor context above):
                \(styleLines.joined(separator: "\n"))
                </style_instructions>
                """
            )
        }

        let shouldIncludeRawVocab = includeRawVocabulary ?? (config.resolvedLanguage == .spanish)
        if shouldIncludeRawVocab {
            let effectiveVocab = config.effectiveVocabulary
            if !effectiveVocab.isEmpty, LocalCleanupVocabularyIndex.fitsInline(effectiveVocab) {
                let vocabJSON = ClearDictationConstants.encodeVocabularyJSON(effectiveVocab)
                sections.append("<vocabulary>\n\(vocabJSON)\n</vocabulary>")
            }
        }

        let snippetsJSON = ClearDictationConstants.encodeSnippetsJSON(config.effectiveSnippets)
        if !snippetsJSON.isEmpty {
            sections.append("<snippets>\n\(snippetsJSON)\n</snippets>")
        }

        return sections.joined(separator: "\n\n")
    }

    /// Builds the user prompt (preserving `<transcript>\n` first for KV-cache prewarm hits) and
    /// separates user-saved dictionary candidates (safe for `postDecodeSpellSnap` and `protectedTerms`)
    /// from cursor-derived candidates. In `auto` language mode, appends fallback `<vocabulary>` JSON
    /// to the user turn only when non-English speech is detected so prewarmed instructions still hit.
    static func buildUserPromptAndCandidates(
        transcript: String,
        config: DictationConfig,
        cursorContext: CursorContext? = nil
    ) -> (prompt: String, dictionaryCandidates: [LocalCleanupSpanRetriever.Candidate]) {
        let effectiveVocab = config.effectiveVocabulary
        let promptCandidates = LocalCleanupSpanRetriever.retrieveCandidatesWithCursorContext(
            vocabulary: effectiveVocab,
            transcript: transcript,
            cursorContext: cursorContext
        )
        let dictionaryCandidates = promptCandidates.filter { effectiveVocab[$0.term] != nil }
        let candidatesBlock = ClearDictationConstants.formatOccurrenceIndexedCandidates(
            promptCandidates,
            in: transcript,
            referentialClueLabel: true
        )
        let userFallbackVocabJSON: String? = {
            // Too large for the prewarmed Spanish instructions: send the relevant entries here instead.
            if config.resolvedLanguage == .spanish {
                return ClearDictationConstants.relevantVocabularyJSON(effectiveVocab, transcript: transcript)
            }
            guard config.resolvedLanguage == .auto,
                  !effectiveVocab.isEmpty,
                  LocalCleanupPromptBuilder.shouldBypassForNonEnglish(
                      transcript: transcript,
                      languageCode: config.language
                  )
            else {
                return nil
            }
            guard LocalCleanupVocabularyIndex.fitsInline(effectiveVocab) else {
                return ClearDictationConstants.relevantVocabularyJSON(effectiveVocab, transcript: transcript)
            }
            return ClearDictationConstants.encodeVocabularyJSON(effectiveVocab)
        }()
        let prompt = ClearDictationConstants.formatUserPrompt(
            transcript: transcript,
            cursorContext: cursorContext,
            vocabularyJSON: userFallbackVocabJSON,
            vocabularyCandidatesBlock: candidatesBlock.isEmpty ? nil : candidatesBlock
        )
        return (prompt, dictionaryCandidates)
    }

    /// Runs deterministic post-decode normalization, spoken-email joining, dictionary-only spell-snapping,
    /// non-cascading snippet expansion, and final `veryCasual` styling (last, so snippets never
    /// double-expand and keep their saved text).
    static func postProcess(
        _ rawContent: String,
        rawTranscript: String,
        config: DictationConfig,
        cursorContext: CursorContext? = nil,
        dictionaryCandidates: [LocalCleanupSpanRetriever.Candidate]
    ) -> String {
        let normalized = ClearDictationConstants.normalizeAppleCleanupOutput(
            rawContent,
            rawTranscript: rawTranscript,
            cursorContext: cursorContext,
            style: nil
        )
        guard !normalized.isEmpty else { return "" }
        let emailsJoined = ClearDictationConstants.normalizeUnjoinedSpokenEmails(
            normalized,
            rawTranscript: rawTranscript
        )
        let snapped = dictionaryCandidates.isEmpty
            ? emailsJoined
            : LocalCleanupSpanRetriever.postDecodeSpellSnap(
                output: emailsJoined,
                rawTranscript: rawTranscript,
                candidates: dictionaryCandidates
            )
        let expanded = LocalCleanupPromptBuilder.expandUnexpandedSnippets(
            in: snapped,
            snippets: config.effectiveSnippets,
            rawTranscript: rawTranscript,
            protectedTerms: Set(dictionaryCandidates.map(\.term))
        )
        return config.style == .veryCasual
            ? VeryCasualStyler(snippets: config.effectiveSnippets, rawTranscript: rawTranscript).finish(expanded)
            : expanded
    }

    public static func clean(
        _ rawTranscript: String,
        config: DictationConfig,
        cursorContext: CursorContext? = nil
    ) async throws -> String {
        try await cleanWithUsage(rawTranscript, config: config, cursorContext: cursorContext).text
    }

    /// Extracts a safe monotonic prefix from a cumulative `streamResponse` snapshot for live text insertion.
    /// Returns `nil` when the snapshot starts with a quote, XML wrapper, or echoed `before_cursor` context
    /// that final normalization may strip, allowing the caller to buffer until completion instead of
    /// flickering wrapper or duplicated text into the host field.
    static func streamingStablePrefix(
        from rawSnapshot: String,
        rawTranscript: String,
        cursorContext: CursorContext? = nil
    ) -> String? {
        let leadingTrimmed = rawSnapshot.drop(while: { $0.isWhitespace || $0.isNewline })
        guard let firstChar = leadingTrimmed.first else { return nil }
        let rawFirst = rawTranscript.drop(while: { $0.isWhitespace || $0.isNewline }).first
        let potentialWrapperChars: Set<Character> = ["\"", "“", "'", "‘", "<"]
        if potentialWrapperChars.contains(firstChar) && rawFirst != firstChar {
            return nil
        }
        if let beforeTrimmed = cursorContext?.beforeCursor.trimmingCharacters(in: .whitespacesAndNewlines),
           !beforeTrimmed.isEmpty
        {
            let trimmedRaw = rawTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmedRaw.range(of: beforeTrimmed, options: [.caseInsensitive, .anchored]) == nil {
                let candidateStr = String(leadingTrimmed)
                let probeLen = min(candidateStr.count, beforeTrimmed.count)
                if probeLen >= 4 {
                    let candPrefix = String(candidateStr.prefix(probeLen))
                    let beforePrefix = String(beforeTrimmed.prefix(probeLen))
                    if candPrefix.caseInsensitiveCompare(beforePrefix) == .orderedSame {
                        return nil
                    }
                }
            }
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
            let model = PrivateCloudComputeLanguageModel()
            let daemonStatus = daemonAvailability(for: model)

            return try await runWithQuotaGate(
                daemonAvailability: daemonStatus,
                onBeforeProbe: {
                    store.clear()
                },
                onServerQuotaLimitReached: {
                    store.clear()
                },
                operation: { isVerificationProbe in
                    let instructions = buildInstructions(config: config)
                    let (prompt, dictionaryCandidates) = buildUserPromptAndCandidates(
                        transcript: trimmed,
                        config: config,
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
                                let session: LanguageModelSession
                                if isVerificationProbe {
                                    session = LanguageModelSession(
                                        model: model,
                                        instructions: Instructions(instructions)
                                    )
                                } else {
                                    session = store.takeSession(matching: instructions) ?? LanguageModelSession(
                                        model: model,
                                        instructions: Instructions(instructions)
                                    )
                                }
                                let options = GenerationOptions(
                                    samplingMode: .greedy,
                                    maximumResponseTokens: maxResponseTokens
                                )

                                let casualStyler = config.style == .veryCasual && onPartialText != nil
                                    ? VeryCasualStyler(snippets: config.effectiveSnippets, rawTranscript: trimmed) : nil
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

                                    if let stable = streamingStablePrefix(
                                        from: content,
                                        rawTranscript: trimmed,
                                        cursorContext: cursorContext
                                    ) {
                                        let styledStable = casualStyler?.live(stable) ?? stable
                                        sawFirstNonEmpty = true
                                        if styledStable.utf8.count > lastEmitted.utf8.count && styledStable.hasPrefix(lastEmitted) {
                                            lastEmitted = styledStable
                                            if !progress.isFinished {
                                                onPartialText(styledStable)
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

                        let cleaned = postProcess(
                            rawContent,
                            rawTranscript: trimmed,
                            config: config,
                            cursorContext: cursorContext,
                            dictionaryCandidates: dictionaryCandidates
                        )
                        guard !cleaned.isEmpty else {
                            throw ApplePrivateCloudCleanupError.recoverableFallback("Private Cloud returned empty text.")
                        }
                        return (text: cleaned, cachedTokens: cachedCount > 0 ? cachedCount : nil)
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch let error as ApplePrivateCloudCleanupError {
                        throw error
                    } catch let pccError as PrivateCloudComputeLanguageModel.Error {
                        switch pccError {
                        case .quotaLimitReached(let info):
                            let isoReset = info.resetDate?.ISO8601Format() ?? "nil"
                            Self.logger.notice("pcc server returned quotaLimitReached resetDate=\(isoReset, privacy: .public)")
                            throw ApplePrivateCloudCleanupError.unavailable(.quotaLimitReached(resetDate: info.resetDate))
                        case .networkFailure:
                            throw ApplePrivateCloudCleanupError.recoverableFallback(
                                ApplePrivateCloudCleanupError.networkDescription
                            )
                        case .serviceUnavailable:
                            throw ApplePrivateCloudCleanupError.recoverableFallback(
                                ApplePrivateCloudCleanupError.unavailableDescription
                            )
                        @unknown default:
                            throw ApplePrivateCloudCleanupError.recoverableFallback(pccError.localizedDescription)
                        }
                    } catch {
                        // Network issues, daily quota limit, or transient PCC unavailability
                        // gracefully fall back to the raw local transcript (or Apple On-Device if enabled).
                        throw fallbackError(for: error)
                    }
                }
            )
        }
        #endif

        throw ApplePrivateCloudCleanupError.unavailable(.requiresIOS27)
    }

    #if canImport(FoundationModels)
    /// Apple localizes its error text, so map typed errors to fixed wording `fallbackReason` recognizes.
    @available(iOS 27.0, macOS 27.0, *)
    static func fallbackError(for error: Error) -> ApplePrivateCloudCleanupError {
        if let lmError = error as? LanguageModelError, case .timeout = lmError {
            return .recoverableFallback(ApplePrivateCloudCleanupError.timeoutDescription)
        }
        if let urlError = error as? URLError, urlError.code != .cancelled {
            return .recoverableFallback(
                urlError.code == .timedOut
                    ? ApplePrivateCloudCleanupError.timeoutDescription
                    : ApplePrivateCloudCleanupError.networkDescription
            )
        }
        if isGuardrailOrRefusal(error) {
            return .recoverableFallback(ApplePrivateCloudCleanupError.guardrailFallbackDescription)
        }
        return .recoverableFallback(error.localizedDescription)
    }

    @available(iOS 27.0, macOS 27.0, *)
    private static func isGuardrailOrRefusal(_ error: Error) -> Bool {
        if let lmError = error as? LanguageModelError {
            switch lmError {
            case .guardrailViolation, .refusal:
                return true
            default:
                break
            }
        }
        #if os(macOS)
        if let genError = error as? LanguageModelSession.GenerationError {
            switch genError {
            case .guardrailViolation, .refusal:
                return true
            default:
                break
            }
        }
        #endif
        let desc = error.localizedDescription
        return desc.localizedCaseInsensitiveContains("guardrail")
            || desc.localizedCaseInsensitiveContains("safety")
    }
    #endif
}

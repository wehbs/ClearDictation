import ClearDictationKit
import CoreML
import Foundation
import os

/// On-device transcription coordinator inside `ClearDictationKeyboard`.
///
/// Key invariants:
/// - Strict engine fidelity: Apple Speech ONLY runs when explicitly selected in Settings, never
///   as an automatic fallback when Cohere Nano is selected.
/// - Loading is gated to `limit >= 131 MB` and `available >= 58 MB` + Neural Engine verification
///   so Cohere Nano never triggers Jetsam OOM kills inside constrained host keyboards.
/// - `loadGuard.beginLoad()` is always paired with `defer { loadGuard.finishLoad(...) }` inside
///   the load task so cancellation or early exit never leaks a false-positive crash flag.
/// - Short cold-open dictations await an in-flight Cohere Nano warm-up instead of bailing out,
///   and `> 30 s` clips chunk sequentially in `<= 30 s` Core ML windows with per-chunk KV release.
@MainActor
final class KeyboardLocalSTTRunner {
    static let shared = KeyboardLocalSTTRunner()

    private static let logger = Logger(subsystem: "wehbellc.ClearDictation", category: "LocalSTT")
    static let reloadCooldownAfterMemoryWarning: TimeInterval = 20
    static let reloadCooldownAfterInconclusive: TimeInterval = 15
    /// Minimum free headroom (`48 MB`: `24 MB` for deferred `WKWebView` boot + `24 MB` transcribe
    /// floor) required to retain a freshly compiled runtime in RAM if a memory warning fired mid-load.
    static let minimumRetainAfterWarningHeadroom: UInt64 =
        CohereNanoModelStore.minimumKeyboardAvailableMemory
        + CohereNanoModelStore.minimumKeyboardTranscribeHeadroom

    private init() {
        OnDeviceModelCoordinator.shared.registerEvictor(for: .cohereKeyboard) { [weak self] in
            await MainActor.run {
                self?.evictIfIdleForPeer() ?? false
            }
        }
    }

    static func shouldSkipForMemoryWarningCooldown(
        lastMemoryWarningAt: Date?,
        now: Date = Date(),
        isUserInitiated: Bool
    ) -> Bool {
        guard !isUserInitiated, let warnedAt = lastMemoryWarningAt else {
            return false
        }
        return now.timeIntervalSince(warnedAt) < reloadCooldownAfterMemoryWarning
    }

    static func shouldSkipForInconclusiveCooldown(
        lastInconclusiveAt: Date?,
        now: Date = Date(),
        isUserInitiated: Bool,
        isColdCompile: Bool = false
    ) -> Bool {
        guard !isUserInitiated, !isColdCompile, let failedAt = lastInconclusiveAt else {
            return false
        }
        return now.timeIntervalSince(failedAt) < reloadCooldownAfterInconclusive
    }

    /// Skips warm speculative reloads when a peer model (Clear Local) is resident and headroom is
    /// below the co-residency threshold (`72 MiB`), preventing post-dictation eviction/reload ping-pong.
    /// Never blocks user-initiated recording/Retry or Twin Dials cold E5RT warmup.
    nonisolated static func shouldSkipSpeculativeWarmLoadForCoResidency(
        isUserInitiated: Bool,
        isColdCompile: Bool,
        peerResident: Bool,
        snapshot: CohereNanoModelStore.KeyboardMemorySnapshot,
        allowUnconstrainedZeroTelemetry: Bool = {
            #if os(macOS) || targetEnvironment(simulator)
            return true
            #else
            return false
            #endif
        }()
    ) -> Bool {
        guard !isUserInitiated, !isColdCompile, peerResident else { return false }
        if allowUnconstrainedZeroTelemetry && snapshot.footprint == 0 && snapshot.available == 0 {
            return false
        }
        return snapshot.available < LocalCleanupModelStore.minimumKeyboardCoResidentHeadroom
    }

    /// True when a user-initiated or cold Cohere Nano load needs to evict an idle resident peer
    /// (Clear Local) before checking load headroom:
    /// - Cold E5RT compiles (`isColdCompile == true`) reclaim below `72 MiB` for compiler spike safety.
    /// - Warm user-initiated loads (`isUserInitiated == true`) reclaim ONLY when below Cohere Nano's
    ///   own load floor (`58 MiB`), preserving co-resident Clear Local at `58–71 MiB` free.
    nonisolated static func canReclaimIdlePeerBeforeLoad(
        isUserInitiated: Bool,
        isColdCompile: Bool,
        peerStatus: OnDeviceModelCoordinator.PeerStatus,
        snapshot: CohereNanoModelStore.KeyboardMemorySnapshot,
        allowUnconstrainedZeroTelemetry: Bool = {
            #if os(macOS) || targetEnvironment(simulator)
            return true
            #else
            return false
            #endif
        }()
    ) -> Bool {
        guard isUserInitiated || isColdCompile else { return false }
        guard peerStatus.resident, peerStatus.allIdle else { return false }
        if allowUnconstrainedZeroTelemetry && snapshot.footprint == 0 && snapshot.available == 0 {
            return false
        }
        guard !snapshot.hasTaskVMInfo || snapshot.limit >= CohereNanoModelStore.minimumKeyboardProcessLimit else {
            return false
        }
        let threshold = isColdCompile
            ? LocalCleanupModelStore.minimumKeyboardCoResidentHeadroom
            : CohereNanoModelStore.minimumKeyboardLoadHeadroom
        return snapshot.available < threshold
    }

    static func canRetainRuntimeAfterMemoryWarning(
        snapshot: CohereNanoModelStore.KeyboardMemorySnapshot,
        allowUnconstrainedZeroTelemetry: Bool = {
            #if os(macOS) || targetEnvironment(simulator)
            return true
            #else
            return false
            #endif
        }()
    ) -> Bool {
        if allowUnconstrainedZeroTelemetry && snapshot.footprint == 0 && snapshot.available == 0 {
            return true
        }
        guard snapshot.available >= minimumRetainAfterWarningHeadroom else { return false }
        return !snapshot.hasTaskVMInfo || snapshot.limit >= CohereNanoModelStore.minimumKeyboardProcessLimit
    }

    private struct LiveChunkSession {
        let generation: UInt64
        let config: DictationConfig
        let languageTokenID: Int32
        var chunker = CohereNanoLiveChunker(minChunkSamples: CohereNanoLiveChunker.keyboardMinChunkSamples)
        var inFlightTask: Task<[String], Error>?
        var emittedAnyChunk = false
        var failed = false
    }

    private let loadGuard = CohereNanoLoadGuard()
    private var notedLaunch = false
    private var loadGeneration: UInt64 = 0
    private var liveSessionGeneration: UInt64 = 0
    private var cachedRuntime: CohereNanoRuntime?
    private var setAsideInProcess = false
    private var lastLoadError: CohereNanoRuntimeError?
    private var loadTask: Task<Void, Never>?
    private var loadWaiters: [UUID: CheckedContinuation<Void, Never>] = [:]
    private struct LoadDismissalState {
        var dismissedGeneration: UInt64 = 0
        var isCoreMLLoadActive = false
    }

    private var lastLoadWorkTask: Task<Void, Never>?
    private let loadDismissalState = OSAllocatedUnfairLock(initialState: LoadDismissalState())
    private var liveSession: LiveChunkSession?
    private var liveAppleSpeechSession: AppleSpeechLiveSession?
    private var liveAppleSpeechLanguage: String?
    private var lastRuntimeWorkTask: Task<Void, Never>?
    private var isTranscribing = false
    private var activeLiveChunkCount = 0
    private var releaseAfterTranscription = false
    private var lastMemoryWarningAt: Date?
    private var lastInconclusiveAt: Date?
    private var usedAppleSpeechInProcess = false

    private var isActivelyInferring: Bool {
        isTranscribing || activeLiveChunkCount > 0 || liveSession?.inFlightTask != nil
    }

    struct LoadState: Equatable, Sendable {
        let isLoading: Bool
        let startedAt: Date?
        /// True when no matching local E5RT cache marker exists for this model, OS, and build,
        /// meaning Core ML will likely run a cold ~20 s Neural Engine specialization compile.
        let isColdCompile: Bool

        static let idle = LoadState(isLoading: false, startedAt: nil, isColdCompile: false)
    }

    private(set) var loadState: LoadState = .idle
    var isLoadingCohereNano: Bool { loadState.isLoading }
    var cohereLoadStartedAt: Date? { loadState.startedAt }
    var isColdCompilingCohereNano: Bool { loadState.isLoading && loadState.isColdCompile }
    private var loadStateObservers: [UUID: @MainActor (LoadState) -> Void] = [:]

    @discardableResult
    func addLoadStateObserver(_ observer: @escaping @MainActor (LoadState) -> Void) -> UUID {
        let id = UUID()
        loadStateObservers[id] = observer
        return id
    }

    func removeLoadStateObserver(_ id: UUID) {
        loadStateObservers.removeValue(forKey: id)
    }

    private func updateLoadState(_ next: LoadState) {
        guard loadState != next else { return }
        loadState = next
        for observer in loadStateObservers.values {
            observer(next)
        }
    }

    /// True when the keyboard is eligible to load Cohere Nano right now and expects a cold E5RT
    /// specialization compile because no matching cache marker exists in this sandbox.
    func willPerformColdCohereWarmup() -> Bool {
        noteLaunchOnce()
        if loadTask != nil {
            return loadState.isColdCompile
        }
        guard cachedRuntime == nil,
              !setAsideInProcess,
              CohereNanoModelStore.isKeyboardEligible(),
              !loadGuard.lastLoadWasInterrupted,
              CohereNanoModelStore.installed() != nil,
              Self.hasNeuralEngine,
              !CohereNanoModelStore.isKeyboardRuntimeWarmed() else {
            return false
        }
        if let warnedAt = lastMemoryWarningAt,
           Date().timeIntervalSince(warnedAt) < Self.reloadCooldownAfterMemoryWarning {
            return false
        }
        let memory = CohereNanoModelStore.KeyboardMemorySnapshot.current()
        if CohereNanoModelStore.allowsKeyboardModelLoad(snapshot: memory) {
            return true
        }
        let peerStatus = OnDeviceModelCoordinator.shared.peerStatus(excluding: .cohereKeyboard)
        return Self.canReclaimIdlePeerBeforeLoad(
            isUserInitiated: false,
            isColdCompile: true,
            peerStatus: peerStatus,
            snapshot: memory
        )
    }

    func warmUpIfNeeded(
        for engine: TranscriptionEngine,
        isUserInitiated: Bool = false,
        releaseAfterColdWarmup: Bool = false
    ) {
        noteLaunchOnce()
        guard engine == .cohereNano else {
            cancelLoadAndRelease()
            return
        }
        if usedAppleSpeechInProcess {
            usedAppleSpeechInProcess = false
            Task {
                await AppleOnDeviceTranscriber.releaseRetainedModels()
            }
        }
        guard cachedRuntime == nil, loadTask == nil else { return }

        if setAsideInProcess || CohereNanoModelStore.isANEPlanMarkedUnsupported() {
            lastLoadError = lastLoadError ?? .neuralEngineUnavailable
            return
        }

        guard CohereNanoModelStore.isKeyboardEligible() else {
            lastLoadError = .hardwareUnsupported
            return
        }

        guard !loadGuard.lastLoadWasInterrupted else {
            lastLoadError = .keyboardLoadPaused
            return
        }

        guard CohereNanoModelStore.installed() != nil else {
            lastLoadError = .modelNotInstalled
            return
        }

        let isColdCompile = !CohereNanoModelStore.isKeyboardRuntimeWarmed()
        if Self.shouldSkipForMemoryWarningCooldown(
            lastMemoryWarningAt: lastMemoryWarningAt,
            isUserInitiated: isUserInitiated
        ) {
            lastLoadError = .lowMemoryHeadroom
            return
        }

        if Self.shouldSkipForInconclusiveCooldown(
            lastInconclusiveAt: lastInconclusiveAt,
            isUserInitiated: isUserInitiated,
            isColdCompile: isColdCompile
        ) {
            lastLoadError = .verificationInconclusive
            return
        }

        let coordinator = OnDeviceModelCoordinator.shared
        let memory = CohereNanoModelStore.KeyboardMemorySnapshot.current()
        let peerStatus = coordinator.peerStatus(excluding: .cohereKeyboard)

        if Self.shouldSkipSpeculativeWarmLoadForCoResidency(
            isUserInitiated: isUserInitiated,
            isColdCompile: isColdCompile,
            peerResident: peerStatus.resident,
            snapshot: memory
        ) {
            Self.logger.notice(
                "cohere-nano: skipping speculative warm reload while Clear Local is resident (avail=\(memory.available >> 20, privacy: .public)MB)"
            )
            return
        }

        let canReclaimPeer = Self.canReclaimIdlePeerBeforeLoad(
            isUserInitiated: isUserInitiated,
            isColdCompile: isColdCompile,
            peerStatus: peerStatus,
            snapshot: memory
        )
        if !CohereNanoModelStore.allowsKeyboardModelLoad(snapshot: memory) && !canReclaimPeer {
            let msg = "Low headroom (\(memory.available >> 20) MB free / \(memory.limit >> 20) MB limit)"
            loadGuard.recordDiagnostic(msg)
            lastLoadError = .lowMemoryHeadroom
            Self.logger.notice("cohere-nano: skipping load (short of memory: avail=\(memory.available >> 20, privacy: .public)MB limit=\(memory.limit >> 20, privacy: .public)MB)")
            return
        }

        guard Self.hasNeuralEngine else {
            // Every 8 GB+ iPhone physically includes an Apple Neural Engine; missing `.neuralEngine`
            // from `availableComputeDevices` indicates a transient `aned` restart/glitch, not permanent incompatibility.
            lastInconclusiveAt = Date()
            lastLoadError = .verificationInconclusive
            loadGuard.recordFailureDiagnostic("Neural Engine compute device transiently unavailable")
            Self.logger.notice("cohere-nano: Neural Engine device transiently unavailable; retryable")
            return
        }

        lastLoadError = nil
        loadGeneration &+= 1
        let activeGen = loadGeneration
        let startedAt = Date()
        updateLoadState(LoadState(isLoading: true, startedAt: startedAt, isColdCompile: isColdCompile))
        let guardCopy = loadGuard

        let priorLoadWork = lastLoadWorkTask
        let dismissalStateBox = loadDismissalState

        enum LoadOutcome: Sendable {
            case notInstalled
            case skippedSpeculative
            case lowMemory
            case unsupportedOnNeuralEngine
            case verificationInconclusive
            case warmedOnDisk
            case committed
        }

        let work = Task.detached(priority: .userInitiated) { [weak self] () async throws -> LoadOutcome in
            // Serialize Core ML loads so a cancelled prior load exits before another 357 MB load starts.
            await priorLoadWork?.value
            try Task.checkCancellation()

            return try await coordinator.withSerializedLoad { [weak self] in
                try Task.checkCancellation()
                guard let installed = CohereNanoModelStore.installed() else { return .notInstalled }
                guard !CohereNanoModelStore.isANEPlanMarkedUnsupported() else { return .unsupportedOnNeuralEngine }

                var preMem = CohereNanoModelStore.KeyboardMemorySnapshot.current()
                let initialPeerStatus = coordinator.peerStatus(excluding: .cohereKeyboard)
                // Re-check speculative co-residency AFTER acquiring the serialized load lock in case
                // a peer became resident while queued.
                if Self.shouldSkipSpeculativeWarmLoadForCoResidency(
                    isUserInitiated: isUserInitiated,
                    isColdCompile: isColdCompile,
                    peerResident: initialPeerStatus.resident,
                    snapshot: preMem
                ) {
                    return .skippedSpeculative
                }
                if Self.canReclaimIdlePeerBeforeLoad(
                    isUserInitiated: isUserInitiated,
                    isColdCompile: isColdCompile,
                    peerStatus: initialPeerStatus,
                    snapshot: preMem
                ) {
                    _ = await coordinator.evictIdlePeers(excluding: .cohereKeyboard)
                    try Task.checkCancellation()
                    let dismissedAfterEvict = dismissalStateBox.withLock { $0.dismissedGeneration >= activeGen }
                    guard !dismissedAfterEvict else { throw CancellationError() }
                    preMem = CohereNanoModelStore.KeyboardMemorySnapshot.current()
                }

                guard CohereNanoModelStore.allowsKeyboardModelLoad(snapshot: preMem) else {
                    guardCopy.recordDiagnostic("Low headroom (\(preMem.available >> 20) MB free / \(preMem.limit >> 20) MB limit)")
                    return .lowMemory
                }

                enum AttemptStep {
                    case finished(LoadOutcome)
                    case commitReady(CohereNanoRuntime)
                    case runComputePlan
                    case evictPeerAndRetry(neuralBeforeEvict: UInt64)
                }

                var ranComputePlan = false
                var evictedPeer = false

                for attempt in 1...3 {
                    let step: AttemptStep = try autoreleasepool {
                        let attemptPre = CohereNanoModelStore.KeyboardMemorySnapshot.current()
                        coordinator.recordNeuralLedgerObservation(
                            attemptPre.neural,
                            hasTaskVMInfo: attemptPre.hasTaskVMInfo
                        )

                        // Atomically verify the keyboard has not dismissed before arming LoadGuard so
                        // `handleDisappear()` cannot interleave `markCleanDismissal()` ahead of `beginLoad()`.
                        let armedLoad = dismissalStateBox.withLock { state -> Bool in
                            guard state.dismissedGeneration < activeGen, !Task.isCancelled else { return false }
                            guardCopy.recordDiagnostic("Loading (\(attemptPre.footprint >> 20) MB used, \(attemptPre.available >> 20) MB free / \(attemptPre.limit >> 20) MB limit)")
                            guardCopy.beginLoad()
                            state.isCoreMLLoadActive = true
                            return true
                        }
                        guard armedLoad else {
                            throw CancellationError()
                        }
                        var finishedOK = false
                        defer {
                            let didSucceed = finishedOK
                            dismissalStateBox.withLock { state in
                                state.isCoreMLLoadActive = false
                                guardCopy.finishLoad(succeeded: didSucceed)
                            }
                        }

                        var runtime: CohereNanoRuntime? = try CohereNanoRuntime(installed: installed)
                        try Task.checkCancellation()
                        let after = CohereNanoModelStore.KeyboardMemorySnapshot.current()
                        coordinator.recordNeuralLedgerObservation(
                            after.neural,
                            hasTaskVMInfo: after.hasTaskVMInfo
                        )

                        let peerStatus = coordinator.peerStatus(excluding: .cohereKeyboard)
                        let planVerified = CohereNanoModelStore.isANEPlanVerified()
                        let runtimeVerified = CohereNanoModelStore.isANERuntimeVerified()
                        let observedNonZero = coordinator.hasObservedNonZeroNeuralLedger()
                        let decision = NeuralEnginePlacementVerifier.evaluate(
                            model: .cohereNano,
                            before: attemptPre,
                            after: after,
                            minDelta: CohereNanoModelStore.minimumNeuralEngineLedgerDelta,
                            isolatedFloor: CohereNanoModelStore.minimumIsolatedNeuralBytes,
                            coResidentFloor: nil,
                            peerResident: peerStatus.resident,
                            peerIsIdle: peerStatus.allIdle,
                            peerRecentlyEvicted: evictedPeer,
                            hasTrustedPlan: planVerified,
                            hasRuntimeVerification: runtimeVerified,
                            observedNonZeroLedgerOnOS: observedNonZero,
                            allowOnDemandComputePlan: !ranComputePlan
                        )

                        switch decision {
                        case .accepted(let source):
                            if source == .ledgerDelta {
                                CohereNanoModelStore.markANERuntimeVerified()
                            }
                            finishedOK = true
                            CohereNanoModelStore.markKeyboardRuntimeWarmed()
                            guardCopy.recordDiagnostic("Ready (\(after.footprint >> 20) MB used, \(after.available >> 20) MB free, \(after.neural >> 20) MB ANE)")
                            if isColdCompile && releaseAfterColdWarmup {
                                // Stage 2 (Clear Local) is queued immediately next in the 2-stage warmup sequence:
                                // release Cohere Nano's runtime right here on the worker thread so its Core ML
                                // allocations begin reclaiming before Stage 2 measures Jetsam headroom.
                                runtime = nil
                                return .finished(.warmedOnDisk)
                            }
                            try Task.checkCancellation()
                            guard let readyRuntime = runtime else {
                                return .finished(.verificationInconclusive)
                            }
                            return .commitReady(readyRuntime)

                        case .needsComputePlan where !ranComputePlan:
                            // Release encoder weights before inspecting MLComputePlan; LoadGuard unwinds on scope exit.
                            runtime = nil
                            return .runComputePlan

                        case .needsPeerEvictionRetry where !evictedPeer:
                            runtime = nil
                            return .evictPeerAndRetry(neuralBeforeEvict: attemptPre.neural)

                        case .inconclusive(let reason):
                            runtime = nil
                            let delta = OnDeviceModelCoordinator.formatSignedDeltaMiB(
                                before: attemptPre.neural,
                                after: after.neural
                            )
                            guardCopy.recordFailureDiagnostic(
                                "ANE inconclusive (\(reason.rawValue), attempt=\(attempt), pre=\(attemptPre.neural >> 20) MB, post=\(after.neural >> 20) MB, delta=\(delta) MB, footprint=\(after.footprint >> 20) MB, avail=\(after.available >> 20) MB, peer=\(peerStatus.resident ? "resident" : "none"), plan=\(planVerified), rt=\(runtimeVerified))"
                            )
                            return .finished(.verificationInconclusive)

                        case .needsComputePlan, .needsPeerEvictionRetry:
                            runtime = nil
                            let delta = OnDeviceModelCoordinator.formatSignedDeltaMiB(
                                before: attemptPre.neural,
                                after: after.neural
                            )
                            guardCopy.recordFailureDiagnostic(
                                "ANE inconclusive (exhausted, attempt=\(attempt), pre=\(attemptPre.neural >> 20) MB, post=\(after.neural >> 20) MB, delta=\(delta) MB, footprint=\(after.footprint >> 20) MB, avail=\(after.available >> 20) MB, peer=\(peerStatus.resident ? "resident" : "none"), plan=\(planVerified), rt=\(runtimeVerified))"
                            )
                            return .finished(.verificationInconclusive)
                        }
                    }

                    switch step {
                    case .finished(let outcome):
                        return outcome

                    case .commitReady(let readyRuntime):
                        // Commit directly onto MainActor while still holding `withSerializedLoad`
                        // so `cachedRuntime` and `coordinator.setResident(true)` flip atomically;
                        // if superseded or rejected, `readyRuntime` deallocates here off MainActor.
                        var heldRuntime: CohereNanoRuntime? = readyRuntime
                        let committed = await MainActor.run { [weak self] () -> Bool in
                            guard let self, self.loadGeneration == activeGen, !Task.isCancelled else {
                                return false
                            }
                            let finalMem = CohereNanoModelStore.KeyboardMemorySnapshot.current()
                            let warnedDuringLoad = self.lastMemoryWarningAt.map { $0 >= startedAt } ?? false
                            if warnedDuringLoad,
                               !Self.canRetainRuntimeAfterMemoryWarning(snapshot: finalMem) {
                                self.cachedRuntime = nil
                                coordinator.setResident(false, for: .cohereKeyboard)
                                self.lastLoadError = nil
                                Self.logger.notice(
                                    "cohere-nano: E5RT warmed on disk; releasing runtime after memory warning (footprint=\(finalMem.footprint >> 20, privacy: .public)MB avail=\(finalMem.available >> 20, privacy: .public)MB)"
                                )
                                return false
                            }
                            self.lastLoadError = nil
                            self.lastInconclusiveAt = nil
                            self.cachedRuntime = readyRuntime
                            coordinator.setResident(true, for: .cohereKeyboard)
                            let elapsed = Date().timeIntervalSince(startedAt)
                            Self.logger.notice(
                                "cohere-nano: ready in \(elapsed, format: .fixed(precision: 2), privacy: .public)s (footprint=\(finalMem.footprint >> 20, privacy: .public)MB avail=\(finalMem.available >> 20, privacy: .public)MB neural=\(finalMem.neural >> 20, privacy: .public)MB)"
                            )
                            return true
                        }
                        if !committed {
                            heldRuntime = nil
                        }
                        _ = heldRuntime
                        return .committed

                    case .runComputePlan:
                        ranComputePlan = true
                        try Task.checkCancellation()
                        guard dismissalStateBox.withLock({ $0.dismissedGeneration < activeGen }) else {
                            throw CancellationError()
                        }
                        switch await NeuralEngineComputePlanInspector.verifyCohereEncoder(at: installed.encoder) {
                        case .supported:
                            CohereNanoModelStore.markANEPlanVerified()
                        case .unsupported(let detail):
                            CohereNanoModelStore.markANEPlanUnsupported()
                            guardCopy.recordFailureDiagnostic("Unsupported on Neural Engine (\(detail))")
                            return .unsupportedOnNeuralEngine
                        case .inconclusive(let detail):
                            guardCopy.recordFailureDiagnostic("Compute plan inconclusive (\(detail))")
                            return .verificationInconclusive
                        }
                        try Task.checkCancellation()
                        guard dismissalStateBox.withLock({ $0.dismissedGeneration < activeGen }) else {
                            throw CancellationError()
                        }
                        let retryMem = CohereNanoModelStore.KeyboardMemorySnapshot.current()
                        guard CohereNanoModelStore.allowsKeyboardModelLoad(snapshot: retryMem) else {
                            guardCopy.recordDiagnostic("Low headroom (\(retryMem.available >> 20) MB free / \(retryMem.limit >> 20) MB limit)")
                            return .lowMemory
                        }

                    case .evictPeerAndRetry(let neuralBeforeEvict):
                        evictedPeer = true
                        _ = await coordinator.evictIdlePeers(excluding: .cohereKeyboard)
                        await OnDeviceModelCoordinator.waitForNeuralDrain(
                            targetFloor: CohereNanoModelStore.minimumIsolatedNeuralBytes,
                            neuralBeforeEvict: neuralBeforeEvict,
                            minDrop: CohereNanoModelStore.minimumNeuralEngineLedgerDelta
                        )
                        try Task.checkCancellation()
                        guard dismissalStateBox.withLock({ $0.dismissedGeneration < activeGen }) else {
                            throw CancellationError()
                        }
                        let retryMem = CohereNanoModelStore.KeyboardMemorySnapshot.current()
                        guard CohereNanoModelStore.allowsKeyboardModelLoad(snapshot: retryMem) else {
                            guardCopy.recordDiagnostic("Low headroom (\(retryMem.available >> 20) MB free / \(retryMem.limit >> 20) MB limit)")
                            return .lowMemory
                        }
                    }
                }
                return .verificationInconclusive
            }
        }
        lastLoadWorkTask = Task { _ = try? await work.value }

        loadTask = Task { [weak self] in
            do {
                let outcome = try await withTaskCancellationHandler {
                    try await work.value
                } onCancel: {
                    work.cancel()
                }
                guard let self, self.loadGeneration == activeGen else { return }
                switch outcome {
                case .notInstalled:
                    self.lastLoadError = .modelNotInstalled
                case .skippedSpeculative:
                    self.lastLoadError = nil
                case .lowMemory:
                    self.lastLoadError = .lowMemoryHeadroom
                case .unsupportedOnNeuralEngine:
                    self.setAsideInProcess = true
                    self.lastLoadError = .neuralEngineUnavailable
                    Self.logger.notice("cohere-nano: affirmative compute plan rejected Neural Engine")
                case .verificationInconclusive:
                    self.lastInconclusiveAt = Date()
                    self.lastLoadError = .verificationInconclusive
                    Self.logger.notice("cohere-nano: ANE placement verification inconclusive; retryable")
                case .warmedOnDisk:
                    self.releaseCachedRuntime()
                    self.lastLoadError = nil
                    self.lastInconclusiveAt = nil
                    let finalMem = CohereNanoModelStore.KeyboardMemorySnapshot.current()
                    let elapsed = Date().timeIntervalSince(startedAt)
                    Self.logger.notice(
                        "cohere-nano: cold E5RT warmed on disk in \(elapsed, format: .fixed(precision: 2), privacy: .public)s; yielded runtime for Clear Local (footprint=\(finalMem.footprint >> 20, privacy: .public)MB avail=\(finalMem.available >> 20, privacy: .public)MB)"
                    )
                case .committed:
                    break
                }
            } catch is CancellationError {
                // Clean cancellation.
            } catch {
                if let self, self.loadGeneration == activeGen {
                    let mapped = (error as? CohereNanoRuntimeError) ?? .loadFailed
                    self.lastLoadError = mapped
                    self.loadGuard.recordFailureDiagnostic("Load failed (\(error.localizedDescription))")
                    Self.logger.error("cohere-nano: load failed: \(error.localizedDescription, privacy: .public)")
                }
            }

            if let self, self.loadGeneration == activeGen {
                self.loadTask = nil
                self.updateLoadState(.idle)
                self.resumeAllLoadWaiters()
            }
        }
    }

    /// Runs a cold Cohere Nano E5RT warmup and awaits completion (or attaches to an already
    /// in-flight load). Returns `true` when Cohere Nano is warmed on disk (or loaded in memory)
    /// and not dismissed/failed. When `releaseAfterColdWarmup` is `true`, the freshly compiled
    /// runtime is released immediately on disk cache completion so Stage 2 (`Clear Local`) starts
    /// with full Jetsam headroom.
    @discardableResult
    func runColdWarmup(releaseAfterColdWarmup: Bool) async -> Bool {
        if loadTask == nil {
            warmUpIfNeeded(
                for: .cohereNano,
                isUserInitiated: false,
                releaseAfterColdWarmup: releaseAfterColdWarmup
            )
        }
        let targetGen = loadGeneration
        if loadTask != nil {
            try? await awaitActiveLoad()
        }
        if releaseAfterColdWarmup {
            releaseCachedRuntimeForLocalCleanupIfNeeded()
        }
        let wasDismissed = loadDismissalState.withLock { $0.dismissedGeneration >= targetGen }
        guard !wasDismissed, lastLoadError == nil else {
            return false
        }
        return cachedRuntime != nil || CohereNanoModelStore.isKeyboardRuntimeWarmed()
    }

    /// Marks an in-flight Core ML load as a clean dismissal so a routine OS extension termination
    /// after the user dismisses the keyboard is never miscounted as a Jetsam OOM crash.
    func handleDisappear() {
        if loadTask != nil {
            let gen = loadGeneration
            let guardCopy = loadGuard
            loadDismissalState.withLock { state in
                state.dismissedGeneration = max(state.dismissedGeneration, gen)
                if state.isCoreMLLoadActive {
                    guardCopy.markCleanDismissal()
                }
            }
        }
    }

    /// Clears clean-dismissal suppression when the keyboard returns visible/active so a
    /// transient disappear/reappear cycle while Stage 1 is compiling does not skip Stage 2.
    func handleAppear() {
        let guardCopy = loadGuard
        loadDismissalState.withLock { state in
            state.dismissedGeneration = 0
            if state.isCoreMLLoadActive {
                guardCopy.beginLoad()
            }
        }
    }

    func handleMemoryWarning() {
        lastMemoryWarningAt = Date()
        // A cold E5RT compile inside Core ML is non-interruptible: cancelling the Swift task
        // wouldn't free compiler RAM early, would falsely unlock Dictate mid-compile, and would
        // drop the warmed cache marker once Core ML finishes. Let it complete and re-evaluate live
        // headroom when it returns.
        let keepColdCompileAlive = loadTask != nil && loadState.isColdCompile
        if !keepColdCompileAlive {
            loadGeneration &+= 1
            loadTask?.cancel()
            loadTask = nil
            updateLoadState(.idle)
            resumeAllLoadWaiters()
        }
        cancelLiveTranscription()
        if isActivelyInferring {
            releaseAfterTranscription = true
        } else {
            releaseCachedRuntime()
        }
        LocalCleanupSpanRetriever.releasePreparedVocabulary()
        Task {
            await AppleOnDeviceTranscriber.releaseRetainedModels()
        }
    }

    /// Starts live background transcription while the user is speaking:
    /// - When Cohere Nano is selected and already loaded, observes 16 kHz PCM for overlapped `>= 20 s`
    ///   chunking (keeping `< 20 s` clips 100% single-pass in memory, force-splitting before `30 s`).
    ///   If Cohere Nano is still warming up, starts/continues warming it without booting Apple Speech
    ///   (unless `deferWarmupUntilLive` is `true`, in which case warm-up waits until `onLive`).
    /// - When Apple Speech is explicitly selected in Settings, streams PCM directly into `SpeechAnalyzer`.
    func beginLiveTranscription(config: DictationConfig, deferWarmupUntilLive: Bool = false) {
        cancelLiveTranscription()
        if config.provider != .off {
            Task.detached(priority: .utility) { LocalCleanupSpanRetriever.prepare(for: config) }
        }
        let languageCode = config.resolvedLanguage.rawValue

        switch config.transcriptionEngine {
        case .cohereNano:
            if cachedRuntime != nil,
               !isTranscribing,
               CohereNanoModelStore.allowsKeyboardTranscription(
                   audioSeconds: Double(CohereNanoLiveChunker.defaultForceSplitSamples) / CohereNanoFrontend.sampleRate
               ) {
                let tokenID = CohereNanoModelStore.tokenID(for: languageCode)
                liveSessionGeneration &+= 1
                liveSession = LiveChunkSession(
                    generation: liveSessionGeneration,
                    config: config,
                    languageTokenID: tokenID
                )
            } else if !deferWarmupUntilLive {
                warmUpIfNeeded(for: .cohereNano, isUserInitiated: true)
            }

        case .appleSpeech:
            usedAppleSpeechInProcess = true
            let vocabTerms = AppleOnDeviceTranscriber.vocabularyHints(for: config)
            if let appleSession = AppleOnDeviceTranscriber.makeLiveSession(
                languageCode: languageCode,
                vocabularyTerms: vocabTerms
            ) {
                liveAppleSpeechSession = appleSession
                liveAppleSpeechLanguage = languageCode
            }
        }
    }

    /// Feeds live PCM16 audio captured during recording into either Cohere Nano's live chunker
    /// or Apple Speech's real-time `SpeechAnalyzer` stream.
    func appendLivePCM16(_ pcm16Data: Data, sampleRate: Double) {
        if let appleSession = liveAppleSpeechSession {
            appleSession.append(pcm16Data: pcm16Data, sampleRate: sampleRate)
            return
        }
        guard liveSession?.failed == false else { return }
        let normalizedPCM16: Data
        if abs(sampleRate - CohereNanoFrontend.sampleRate) < 1.0 {
            normalizedPCM16 = pcm16Data
        } else if let resampled = CohereNanoFrontend.resamplePCM16To16k(pcm16Data, fromSampleRate: sampleRate) {
            normalizedPCM16 = resampled
        } else {
            cancelLiveTranscription()
            return
        }
        guard let runtime = cachedRuntime else {
            cancelLiveTranscription()
            return
        }

        // Mutate the stored chunker in place so every 100 ms append avoids copy-on-write duplication
        // of the accumulated PCM buffer.
        guard let readyChunks = liveSession?.chunker.append(pcm16Data: normalizedPCM16),
              !readyChunks.isEmpty,
              var session = liveSession else {
            return
        }

        let tokenID = session.languageTokenID
        let transcriptMode = CohereNanoTranscriptMode.recommended(for: session.config)
        for chunk in readyChunks {
            guard !CohereNanoFrontend.isSilent(chunk[...]) else { continue }
            guard CohereNanoModelStore.allowsKeyboardTranscription(
                audioSeconds: Double(chunk.count) / CohereNanoFrontend.sampleRate
            ) else {
                session.failed = true
                session.inFlightTask?.cancel()
                session.inFlightTask = nil
                liveSession = session
                return
            }
            session.emittedAnyChunk = true
            let previousTask = session.inFlightTask
            let priorRuntimeWork = lastRuntimeWorkTask
            activeLiveChunkCount += 1
            OnDeviceModelCoordinator.shared.beginInference(for: .cohereKeyboard)
            let nextTask = Task.detached(priority: .userInitiated) { [weak self] () async throws -> [String] in
                defer {
                    OnDeviceModelCoordinator.shared.endInference(for: .cohereKeyboard)
                    Task { @MainActor [weak self] in
                        guard let self else { return }
                        self.activeLiveChunkCount = max(0, self.activeLiveChunkCount - 1)
                        if self.releaseAfterTranscription && !self.isActivelyInferring {
                            self.releaseAfterTranscription = false
                            self.releaseCachedRuntime()
                        }
                    }
                }
                await priorRuntimeWork?.value
                var accumulated = try await (previousTask?.value ?? [])
                try Task.checkCancellation()
                let text = try runtime.transcribe(
                    samples: chunk,
                    languageTokenID: tokenID,
                    transcriptMode: transcriptMode
                )
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    accumulated.append(trimmed)
                }
                return accumulated
            }
            session.inFlightTask = nextTask
            lastRuntimeWorkTask = Task { _ = try? await nextTask.value }
        }
        liveSession = session
    }

    func cancelLiveTranscription() {
        liveSessionGeneration &+= 1
        liveSession?.inFlightTask?.cancel()
        liveSession?.chunker.reset()
        liveSession = nil
        liveAppleSpeechSession?.cancel()
        liveAppleSpeechSession = nil
        liveAppleSpeechLanguage = nil
    }

    func transcribe(wavURL: URL, config: DictationConfig) async throws -> String {
        try await transcribeWithEngine(wavURL: wavURL, config: config).text
    }

    func transcribeWithEngine(wavURL: URL, config: DictationConfig) async throws -> LocalTranscriptionOutput {
        noteLaunchOnce()
        let languageCode = config.resolvedLanguage.rawValue
        let activeLiveSession = liveSession
        liveSession = nil
        let activeAppleSession = liveAppleSpeechSession
        let activeAppleLanguage = liveAppleSpeechLanguage
        liveAppleSpeechSession = nil
        liveAppleSpeechLanguage = nil

        switch config.transcriptionEngine {
        case .cohereNano:
            activeAppleSession?.cancel()
            // Fast path A: Live chunk session captured PCM in memory (and may already have
            // finished earlier chunks in the background on long >= 20 s recordings!).
            if let runtime = cachedRuntime,
               !isTranscribing,
               var session = activeLiveSession,
               !session.failed,
               session.languageTokenID == CohereNanoModelStore.tokenID(for: languageCode) {
                let tailSamples = session.chunker.flushTranscriptionTail()
                let tailSeconds = Double(tailSamples.count) / CohereNanoFrontend.sampleRate
                let tailAllowed = tailSamples.isEmpty || CohereNanoModelStore.allowsKeyboardTranscription(audioSeconds: tailSeconds)
                let canUseLivePath = tailAllowed && (session.emittedAnyChunk || !tailSamples.isEmpty)

                if canUseLivePath {
                    isTranscribing = true
                    OnDeviceModelCoordinator.shared.beginInference(for: .cohereKeyboard)
                    defer {
                        isTranscribing = false
                        OnDeviceModelCoordinator.shared.endInference(for: .cohereKeyboard)
                        if releaseAfterTranscription && !isActivelyInferring {
                            releaseAfterTranscription = false
                            releaseCachedRuntime()
                        }
                    }
                    let tokenID = session.languageTokenID
                    let transcriptMode = CohereNanoTranscriptMode.recommended(for: config)
                    let priorTask = session.inFlightTask
                    let priorRuntimeWork = lastRuntimeWorkTask
                    let emittedEarlierChunk = session.emittedAnyChunk
                    let work = Task.detached(priority: .userInitiated) { () async throws -> (text: String, ranInference: Bool) in
                        await priorRuntimeWork?.value
                        var parts = try await (priorTask?.value ?? [])
                        var ranInference = emittedEarlierChunk
                        try Task.checkCancellation()
                        if !tailSamples.isEmpty,
                           !CohereNanoFrontend.isSilent(tailSamples[...]) {
                            ranInference = true
                            let tailText = try runtime.transcribe(
                                samples: tailSamples,
                                languageTokenID: tokenID,
                                transcriptMode: transcriptMode
                            )
                            let trimmedTail = tailText.trimmingCharacters(in: .whitespacesAndNewlines)
                            if !trimmedTail.isEmpty {
                                parts.append(trimmedTail)
                            }
                        }
                        return (CohereNanoFrontend.joinTranscripts(parts), ranInference)
                    }
                    lastRuntimeWorkTask = Task { _ = try? await work.value }
                    do {
                        let output = try await withTaskCancellationHandler {
                            try await work.value
                        } onCancel: {
                            priorTask?.cancel()
                            work.cancel()
                        }
                        let trimmedText = output.text.trimmingCharacters(in: .whitespacesAndNewlines)
                        if trimmedText.isEmpty && output.ranInference {
                            Self.logger.warning("cohere-nano: live path returned empty transcript after inference; releasing runtime")
                            releaseCachedRuntime()
                        }
                        return LocalTranscriptionOutput(
                            text: trimmedText,
                            engine: .cohereNano
                        )
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch {
                        if Task.isCancelled {
                            throw CancellationError()
                        }
                        Self.logger.error("cohere-nano: live chunk transcribe failed: \(error.localizedDescription, privacy: .public)")
                        releaseCachedRuntime()
                        throw error
                    }
                } else {
                    session.inFlightTask?.cancel()
                }
            } else {
                activeLiveSession?.inFlightTask?.cancel()
            }

            // Fast path B: Disk WAV transcription (used when Cohere finished warming during recording,
            // on short cold-open dictations awaiting in-flight warm-up, or on Retry).
            let runtime = try await ensureCohereRuntimeLoaded()
            if isTranscribing {
                await lastRuntimeWorkTask?.value
                try Task.checkCancellation()
            }
            let estimatedSeconds = Self.estimatedPCM16DurationSeconds(at: wavURL)
            guard CohereNanoModelStore.allowsKeyboardChunkedTranscription(audioSeconds: estimatedSeconds) else {
                let mem = CohereNanoModelStore.KeyboardMemorySnapshot.current()
                loadGuard.recordDiagnostic("Low transcribe headroom (\(mem.available >> 20) MB free / \(mem.limit >> 20) MB limit)")
                throw CohereNanoRuntimeError.lowMemoryHeadroom
            }

            isTranscribing = true
            OnDeviceModelCoordinator.shared.beginInference(for: .cohereKeyboard)
            defer {
                isTranscribing = false
                OnDeviceModelCoordinator.shared.endInference(for: .cohereKeyboard)
                if releaseAfterTranscription && !isActivelyInferring {
                    releaseAfterTranscription = false
                    releaseCachedRuntime()
                }
            }
            let tokenID = CohereNanoModelStore.tokenID(for: languageCode)
            let transcriptMode = CohereNanoTranscriptMode.recommended(for: config)
            let priorRuntimeWork = lastRuntimeWorkTask
            let work = Task.detached(priority: .userInitiated) { () async throws -> (text: String, ranInference: Bool) in
                await priorRuntimeWork?.value
                try Task.checkCancellation()
                let samples = try CohereNanoFrontend.loadAudio16kMono(from: wavURL)
                guard !CohereNanoFrontend.isSilent(samples[...]) else {
                    return ("", false)
                }
                let text = try runtime.transcribe(
                    samples: samples,
                    languageTokenID: tokenID,
                    transcriptMode: transcriptMode
                )
                return (text, true)
            }
            lastRuntimeWorkTask = Task { _ = try? await work.value }
            do {
                let output = try await withTaskCancellationHandler {
                    try await work.value
                } onCancel: {
                    work.cancel()
                }
                let trimmedText = output.text.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmedText.isEmpty && output.ranInference {
                    Self.logger.warning("cohere-nano: batch WAV returned empty transcript after inference; releasing runtime")
                    releaseCachedRuntime()
                }
                return LocalTranscriptionOutput(
                    text: trimmedText,
                    engine: .cohereNano
                )
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                if Task.isCancelled {
                    throw CancellationError()
                }
                Self.logger.error("cohere-nano: transcribe failed: \(error.localizedDescription, privacy: .public)")
                releaseCachedRuntime()
                throw error
            }

        case .appleSpeech:
            usedAppleSpeechInProcess = true
            activeLiveSession?.inFlightTask?.cancel()
            try Task.checkCancellation()

            // Fast path C: Live-streaming Apple SpeechAnalyzer already processed audio during recording.
            if let appleSession = activeAppleSession {
                if activeAppleLanguage == languageCode {
                    do {
                        let streamedText = try await appleSession.finish()
                        let trimmed = streamedText.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !trimmed.isEmpty {
                            return LocalTranscriptionOutput(text: trimmed, engine: .appleSpeech)
                        }
                        Self.logger.notice("apple-speech: live stream returned empty text; retrying batch file transcription")
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch {
                        if Task.isCancelled {
                            throw CancellationError()
                        }
                        Self.logger.error("apple-speech: live stream failed, falling back to batch WAV: \(error.localizedDescription, privacy: .public)")
                    }
                } else {
                    appleSession.cancel()
                }
            }

            try Task.checkCancellation()
            let vocabTerms = AppleOnDeviceTranscriber.vocabularyHints(for: config)
            let text = try await AppleOnDeviceTranscriber.transcribe(
                wavURL: wavURL,
                languageCode: languageCode,
                vocabularyTerms: vocabTerms
            )
            return LocalTranscriptionOutput(text: text, engine: .appleSpeech)
        }
    }

    // MARK: - Private

    private func ensureCohereRuntimeLoaded() async throws -> CohereNanoRuntime {
        if let runtime = cachedRuntime {
            return runtime
        }
        if loadTask == nil {
            warmUpIfNeeded(for: .cohereNano, isUserInitiated: true)
        }
        if loadTask != nil {
            try await awaitActiveLoad()
        }
        if let runtime = cachedRuntime {
            return runtime
        }
        throw lastLoadError ?? .lowMemoryHeadroom
    }

    private func awaitActiveLoad() async throws {
        guard loadTask != nil else { return }
        let waiterID = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                if loadTask == nil || Task.isCancelled {
                    continuation.resume()
                } else {
                    loadWaiters[waiterID] = continuation
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.resumeLoadWaiter(id: waiterID)
            }
        }
        try Task.checkCancellation()
    }

    private func resumeLoadWaiter(id: UUID) {
        loadWaiters.removeValue(forKey: id)?.resume()
    }

    private func resumeAllLoadWaiters() {
        let waiters = loadWaiters
        loadWaiters.removeAll()
        for continuation in waiters.values {
            continuation.resume()
        }
    }

    private func noteLaunchOnce() {
        guard !notedLaunch else { return }
        notedLaunch = true
        loadGuard.noteLaunch()
    }

    private func cancelLoadAndRelease() {
        cancelLiveTranscription()
        loadGeneration &+= 1
        loadTask?.cancel()
        loadTask = nil
        updateLoadState(.idle)
        resumeAllLoadWaiters()
        setAsideInProcess = false
        lastLoadError = nil
        lastInconclusiveAt = nil
        if isActivelyInferring {
            releaseAfterTranscription = true
        } else {
            releaseCachedRuntime()
        }
    }

    /// Releases the cached Cohere Nano runtime before loading Clear Local so both models never
    /// compete for peak keyboard extension memory.
    func releaseCachedRuntimeForLocalCleanupIfNeeded() {
        guard cachedRuntime != nil, !isActivelyInferring, loadTask == nil else { return }
        let mem = CohereNanoModelStore.KeyboardMemorySnapshot.current()
        Self.logger.notice(
            "cohere-nano: yielding cached runtime before Clear Local load (footprint=\(mem.footprint >> 20, privacy: .public)MB avail=\(mem.available >> 20, privacy: .public)MB)"
        )
        releaseCachedRuntime()
    }

    @discardableResult
    private func evictIfIdleForPeer() -> Bool {
        guard cachedRuntime != nil, !isActivelyInferring, loadTask == nil else { return false }
        releaseCachedRuntime()
        return true
    }

    private func releaseCachedRuntime() {
        let dropped = cachedRuntime
        cachedRuntime = nil
        OnDeviceModelCoordinator.shared.setResident(false, for: .cohereKeyboard)
        if let dropped {
            Task.detached(priority: .utility) { _ = dropped }
        }
    }

    /// Estimates duration from the WAV header's actual byte rate (falling back to 16 kHz mono
    /// 32,000 bytes/sec) so lower-rate Bluetooth HFP (8 kHz) clips aren't underestimated.
    static func estimatedPCM16DurationSeconds(at url: URL) -> Double {
        guard let bytes = CohereNanoModelStore.fileSize(of: url), bytes > 44 else { return 0 }
        var bytesPerSecond = 32_000.0
        if let handle = try? FileHandle(forReadingFrom: url) {
            defer { try? handle.close() }
            if let header = try? handle.read(upToCount: 44), header.count >= 32 {
                let byteRate = header.withUnsafeBytes { raw -> UInt32 in
                    UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: 28, as: UInt32.self))
                }
                if byteRate >= 4_000 && byteRate <= 768_000 {
                    bytesPerSecond = Double(byteRate)
                }
            }
        }
        return Double(bytes - 44) / bytesPerSecond
    }

    nonisolated private static var hasNeuralEngine: Bool {
        #if targetEnvironment(simulator)
        return true
        #else
        return MLModel.availableComputeDevices.contains { device in
            if case .neuralEngine = device { return true }
            return false
        }
        #endif
    }
}

/// Process-scoped coordinator for Clear Local's one-time keyboard Neural Engine compilation.
/// Survives `KeyboardViewController` teardown/recreation cycles, notifies every active
/// `KeyboardViewModel` observer by token, and retries transient post-Cohere `lowMemoryHeadroom`
/// spikes while Jetsam reclaims compiler pages instead of silently aborting Stage 2.
@MainActor
final class KeyboardLocalCleanupWarmupRunner {
    static let shared = KeyboardLocalCleanupWarmupRunner()

    private static let logger = Logger(subsystem: "wehbellc.ClearDictation", category: "LocalCleanupWarmup")
    static let defaultPostSpeechSettleDelay: Duration = .milliseconds(250)
    static let defaultHeadroomRetryDelay: Duration = .milliseconds(350)
    static let defaultMaxHeadroomRetries = 10

    struct LoadState: Equatable, Sendable {
        let isLoading: Bool
        let startedAt: Date?
        let followedSpeechWarmup: Bool

        init(isLoading: Bool, startedAt: Date?, followedSpeechWarmup: Bool = false) {
            self.isLoading = isLoading
            self.startedAt = startedAt
            self.followedSpeechWarmup = followedSpeechWarmup
        }

        static let idle = LoadState(isLoading: false, startedAt: nil, followedSpeechWarmup: false)
    }

    private(set) var loadState: LoadState = .idle
    var isWarmingUp: Bool { loadState.isLoading }

    private var warmupTask: Task<Bool, Never>?
    private var warmupGeneration: UInt64 = 0
    private let dismissedWarmupGeneration = OSAllocatedUnfairLock<UInt64>(initialState: 0)
    private var observers: [UUID: @MainActor (LoadState) -> Void] = [:]

    @discardableResult
    func addObserver(_ observer: @escaping @MainActor (LoadState) -> Void) -> UUID {
        let id = UUID()
        observers[id] = observer
        return id
    }

    func removeObserver(_ id: UUID) {
        observers.removeValue(forKey: id)
    }

    /// Marks any pending settle/retry/load for the current warmup generation as dismissed so
    /// `LocalCleanupRuntimeCache.prewarm` never arms `loadGuard.beginLoad()` after clean dismissal.
    func handleDisappear() {
        guard warmupTask != nil else { return }
        let gen = warmupGeneration
        dismissedWarmupGeneration.withLock { dismissedGen in
            dismissedGen = max(dismissedGen, gen)
        }
        LocalCleanupRuntimeCache.shared.markCleanDismissal()
    }

    /// Clears clean-dismissal suppression when the keyboard returns visible/active while
    /// Clear Local's cold warmup is still in flight so retries and completion proceed normally.
    func handleAppear() {
        dismissedWarmupGeneration.withLock { $0 = 0 }
        LocalCleanupRuntimeCache.shared.rearmLoadGuardIfLoading()
    }

    func startIfNeeded(
        followedSpeechWarmup: Bool = false,
        settleDelay: Duration = defaultPostSpeechSettleDelay,
        retryDelay: Duration = defaultHeadroomRetryDelay,
        maxHeadroomRetries: Int = defaultMaxHeadroomRetries,
        prewarmWork: (@Sendable () async throws -> Void)? = nil
    ) {
        guard warmupTask == nil else { return }
        warmupGeneration &+= 1
        let activeGen = warmupGeneration
        let dismissedGenBox = dismissedWarmupGeneration
        let isDismissed: @Sendable () -> Bool = {
            dismissedGenBox.withLock { $0 >= activeGen }
        }
        let startedAt = Date()
        updateState(LoadState(isLoading: true, startedAt: startedAt, followedSpeechWarmup: followedSpeechWarmup))
        let usesDefaultPrewarm = prewarmWork == nil
        let runPrewarm: @Sendable () async throws -> Void = prewarmWork ?? {
            try await LocalCleanupRuntimeCache.shared.prewarm(shouldAbortBeforeLoad: isDismissed)
        }
        warmupTask = Task { @MainActor [weak self] () -> Bool in
            defer {
                self?.warmupTask = nil
                self?.updateState(.idle)
            }
            if usesDefaultPrewarm {
                KeyboardLocalSTTRunner.shared.releaseCachedRuntimeForLocalCleanupIfNeeded()
                if followedSpeechWarmup && settleDelay > .zero {
                    // Brief pause after Cohere Nano's cold E5RT compile so Core ML / Jetsam
                    // finishes reclaiming temporary compiler pages before Stage 2 measures memory.
                    try? await Task.sleep(for: settleDelay)
                }
            }
            guard !Task.isCancelled, !isDismissed() else { return false }
            let totalAttempts = max(1, maxHeadroomRetries + 1)
            var inconclusiveRetries = 0
            let maxInconclusiveRetries = 2
            var prefillRetries = 0
            let maxPrefillRetries = 1
            for attempt in 1...totalAttempts {
                guard !Task.isCancelled, !isDismissed() else { return false }
                do {
                    try await runPrewarm()
                    let elapsed = Date().timeIntervalSince(startedAt)
                    let mem = CohereNanoModelStore.KeyboardMemorySnapshot.current()
                    Self.logger.notice(
                        "clear-local: warmup ready in \(elapsed, format: .fixed(precision: 2), privacy: .public)s on attempt \(attempt, privacy: .public) (footprint=\(mem.footprint >> 20, privacy: .public)MB avail=\(mem.available >> 20, privacy: .public)MB neural=\(mem.neural >> 20, privacy: .public)MB)"
                    )
                    return true
                } catch is CancellationError {
                    return false
                } catch LocalCleanupRuntimeError.prefillUnavailable where prefillRetries < maxPrefillRetries && attempt < totalAttempts {
                    prefillRetries += 1
                    guard !Task.isCancelled, !isDismissed() else { return false }
                    let mem = CohereNanoModelStore.KeyboardMemorySnapshot.current()
                    Self.logger.notice(
                        "clear-local: prefill unavailable on attempt \(attempt, privacy: .public); retrying \(prefillRetries, privacy: .public)/\(maxPrefillRetries, privacy: .public) (footprint=\(mem.footprint >> 20, privacy: .public)MB avail=\(mem.available >> 20, privacy: .public)MB)"
                    )
                    if usesDefaultPrewarm {
                        KeyboardLocalSTTRunner.shared.releaseCachedRuntimeForLocalCleanupIfNeeded()
                    }
                    if retryDelay > .zero {
                        try? await Task.sleep(for: retryDelay)
                    }
                } catch LocalCleanupRuntimeError.lowMemoryHeadroom where attempt < totalAttempts {
                    guard !Task.isCancelled, !isDismissed() else { return false }
                    let mem = CohereNanoModelStore.KeyboardMemorySnapshot.current()
                    Self.logger.notice(
                        "clear-local: waiting for Jetsam headroom before retry \(attempt, privacy: .public)/\(maxHeadroomRetries, privacy: .public) (footprint=\(mem.footprint >> 20, privacy: .public)MB avail=\(mem.available >> 20, privacy: .public)MB)"
                    )
                    if usesDefaultPrewarm {
                        KeyboardLocalSTTRunner.shared.releaseCachedRuntimeForLocalCleanupIfNeeded()
                    }
                    if retryDelay > .zero {
                        try? await Task.sleep(for: retryDelay)
                    }
                } catch LocalCleanupRuntimeError.verificationInconclusive where inconclusiveRetries < maxInconclusiveRetries && attempt < totalAttempts {
                    inconclusiveRetries += 1
                    guard !Task.isCancelled, !isDismissed() else { return false }
                    let mem = CohereNanoModelStore.KeyboardMemorySnapshot.current()
                    Self.logger.notice(
                        "clear-local: ANE verification inconclusive on attempt \(attempt, privacy: .public); retrying \(inconclusiveRetries, privacy: .public)/\(maxInconclusiveRetries, privacy: .public) (footprint=\(mem.footprint >> 20, privacy: .public)MB avail=\(mem.available >> 20, privacy: .public)MB neural=\(mem.neural >> 20, privacy: .public)MB)"
                    )
                    if usesDefaultPrewarm {
                        KeyboardLocalSTTRunner.shared.releaseCachedRuntimeForLocalCleanupIfNeeded()
                    }
                    if retryDelay > .zero {
                        try? await Task.sleep(for: retryDelay)
                    }
                } catch {
                    let mem = CohereNanoModelStore.KeyboardMemorySnapshot.current()
                    Self.logger.error(
                        "clear-local: warmup failed on attempt \(attempt, privacy: .public): \(error.localizedDescription, privacy: .public) (footprint=\(mem.footprint >> 20, privacy: .public)MB avail=\(mem.available >> 20, privacy: .public)MB)"
                    )
                    return false
                }
            }
            return false
        }
    }

    @discardableResult
    func runAndAwait(
        followedSpeechWarmup: Bool = false,
        settleDelay: Duration = defaultPostSpeechSettleDelay,
        retryDelay: Duration = defaultHeadroomRetryDelay,
        maxHeadroomRetries: Int = defaultMaxHeadroomRetries,
        prewarmWork: (@Sendable () async throws -> Void)? = nil
    ) async -> Bool {
        startIfNeeded(
            followedSpeechWarmup: followedSpeechWarmup,
            settleDelay: settleDelay,
            retryDelay: retryDelay,
            maxHeadroomRetries: maxHeadroomRetries,
            prewarmWork: prewarmWork
        )
        return await (warmupTask?.value ?? false)
    }

    func handleMemoryWarning() {
        // Core ML E5RT compilation is non-interruptible; let an active compile finish writing its
        // cache rather than falsely unlocking Dictate mid-compile.
    }

    private func updateState(_ next: LoadState) {
        guard loadState != next else { return }
        loadState = next
        for observer in observers.values {
            observer(next)
        }
    }
}

/// Process-scoped atomic coordinator for one-time Neural Engine setup across `Cohere Nano`
/// (Stage 1) and `Clear Local` (Stage 2).
///
/// Running both stages inside a single process-level sequence guarantees:
/// - Stage 1 and Stage 2 never split apart across `viewDidLoad`/`viewWillAppear` timing,
///   visibility changes, or `KeyboardViewController` teardown/recreation.
/// - Zero `.idle` gap between Stage 1 and Stage 2 (Cohere Nano checks off while Clear Local
///   begins sweeping immediately).
/// - A crisp completion beat where the finished dial(s) display their checkmark + `Ready`
///   before revealing `Dictate` — and never falsely reports "Ready" when a stage failed or dismissed.
@MainActor
final class KeyboardWarmupSequenceCoordinator {
    static let shared = KeyboardWarmupSequenceCoordinator()

    private static let logger = Logger(subsystem: "wehbellc.ClearDictation", category: "WarmupSequence")
    static let defaultTwoStageCompletionBeat: Duration = .milliseconds(750)
    static let defaultSingleStageCompletionBeat: Duration = .milliseconds(550)

    enum Stage: Equatable, Sendable {
        case speech
        case cleanup
    }

    enum Phase: Equatable, Sendable {
        case idle
        case speech(startedAt: Date, includesCleanup: Bool)
        case cleanup(startedAt: Date, followedSpeech: Bool)
        case completed(includesBothStages: Bool, finalStage: Stage, completedAt: Date)

        var isActive: Bool {
            self != .idle
        }
    }

    struct CompletedCleanupFingerprint: Equatable, Sendable {
        let marker: String
        let completeMarkerModifiedAt: Date?

        static func current(in directory: URL = LocalCleanupModelStore.directory) -> CompletedCleanupFingerprint? {
            guard let installed = LocalCleanupModelStore.installed(in: directory) else {
                return nil
            }
            let markerFile = installed.directory.appendingPathComponent(LocalCleanupModelStore.completeMarker)
            let mtime = (try? markerFile.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
            return CompletedCleanupFingerprint(marker: installed.marker, completeMarkerModifiedAt: mtime)
        }
    }

    private(set) var phase: Phase = .idle
    private(set) var didCompleteSequenceInProcess: Bool = false
    private(set) var completedCleanupFingerprint: CompletedCleanupFingerprint?
    var isActive: Bool { phase.isActive }

    func hasCompletedCleanupInProcessForCurrentInstall(
        in directory: URL = LocalCleanupModelStore.directory
    ) -> Bool {
        guard let completed = completedCleanupFingerprint,
              let current = CompletedCleanupFingerprint.current(in: directory) else {
            return false
        }
        return completed == current
    }

    private var sequenceTask: Task<Void, Never>?
    private var sequenceGeneration: UInt64 = 0
    private let dismissedSequenceGeneration = OSAllocatedUnfairLock<UInt64>(initialState: 0)
    private var observers: [UUID: @MainActor (Phase) -> Void] = [:]

    @discardableResult
    func addObserver(_ observer: @escaping @MainActor (Phase) -> Void) -> UUID {
        let id = UUID()
        observers[id] = observer
        return id
    }

    func removeObserver(_ id: UUID) {
        observers.removeValue(forKey: id)
    }

    /// Prevents an active sequence from starting Stage 2 (or arming Clear Local's `beginLoad()`)
    /// after the keyboard has already dismissed.
    func handleDisappear() {
        if sequenceTask != nil {
            let gen = sequenceGeneration
            dismissedSequenceGeneration.withLock { dismissedGen in
                dismissedGen = max(dismissedGen, gen)
            }
        }
        KeyboardLocalCleanupWarmupRunner.shared.handleDisappear()
    }

    /// Clears clean-dismissal suppression when the keyboard returns visible/active while a
    /// warmup sequence is still in flight so Stage 1 -> Stage 2 handoff is never skipped.
    func handleAppear() {
        dismissedSequenceGeneration.withLock { $0 = 0 }
        KeyboardLocalCleanupWarmupRunner.shared.handleAppear()
    }

    /// Starts a 1-stage or 2-stage one-time Neural Engine warmup sequence if none is active.
    func startIfNeeded(
        needsSpeech: Bool,
        needsCleanup: Bool,
        twoStageCompletionBeat: Duration = defaultTwoStageCompletionBeat,
        singleStageCompletionBeat: Duration = defaultSingleStageCompletionBeat,
        onWarmupInProgressChanged: (@MainActor (Bool) -> Void)? = nil,
        speechWork: (@MainActor (_ releaseAfterColdWarmup: Bool) async -> Bool)? = nil,
        cleanupWork: (@MainActor (_ followedSpeechWarmup: Bool) async -> Bool)? = nil
    ) {
        guard sequenceTask == nil, needsSpeech || needsCleanup else { return }

        sequenceGeneration &+= 1
        let activeGen = sequenceGeneration
        let dismissedGenBox = dismissedSequenceGeneration
        let isDismissed: @MainActor () -> Bool = {
            dismissedGenBox.withLock { $0 >= activeGen }
        }

        let includesBoth = needsSpeech && needsCleanup
        let updateSharedInProgress: @MainActor (Bool) -> Void = onWarmupInProgressChanged ?? { active in
            CohereNanoModelStore.setKeyboardWarmupInProgress(active)
        }
        let runSpeech: @MainActor (Bool) async -> Bool = speechWork ?? { releaseAfter in
            await KeyboardLocalSTTRunner.shared.runColdWarmup(releaseAfterColdWarmup: releaseAfter)
        }
        let runCleanup: @MainActor (Bool) async -> Bool = cleanupWork ?? { followedSpeech in
            await KeyboardLocalCleanupWarmupRunner.shared.runAndAwait(followedSpeechWarmup: followedSpeech)
        }

        Self.logger.notice(
            "warmup-sequence: starting (speech=\(needsSpeech, privacy: .public), cleanup=\(needsCleanup, privacy: .public))"
        )
        updateSharedInProgress(true)

        if needsSpeech {
            updatePhase(.speech(startedAt: Date(), includesCleanup: needsCleanup))
        } else {
            updatePhase(.cleanup(startedAt: Date(), followedSpeech: false))
        }

        sequenceTask = Task { @MainActor [weak self] in
            guard let self else { return }
            var completedAllRequiredStages = false
            defer {
                self.sequenceTask = nil
                if completedAllRequiredStages {
                    self.didCompleteSequenceInProcess = true
                    if needsCleanup {
                        self.completedCleanupFingerprint = CompletedCleanupFingerprint.current()
                    }
                }
                updateSharedInProgress(false)
                self.updatePhase(.idle)
            }

            if needsSpeech {
                let speechOK = await runSpeech(needsCleanup)
                guard speechOK, !isDismissed() else {
                    Self.logger.notice(
                        "warmup-sequence: stopping after Stage 1 (speechOK=\(speechOK, privacy: .public), dismissed=\(isDismissed(), privacy: .public))"
                    )
                    return
                }
                if needsCleanup {
                    // Transition directly from Stage 1 -> Stage 2 with zero `.idle` gap and
                    // re-assert the shared in-progress flag (Stage 1's `markKeyboardRuntimeWarmed`
                    // clears it upon Cohere completion).
                    updateSharedInProgress(true)
                    self.updatePhase(.cleanup(startedAt: Date(), followedSpeech: true))
                    let cleanupOK = await runCleanup(true)
                    guard cleanupOK, !isDismissed() else {
                        Self.logger.notice(
                            "warmup-sequence: Stage 2 incomplete (cleanupOK=\(cleanupOK, privacy: .public), dismissed=\(isDismissed(), privacy: .public))"
                        )
                        return
                    }
                }
                completedAllRequiredStages = true
            } else if needsCleanup {
                let cleanupOK = await runCleanup(false)
                guard cleanupOK, !isDismissed() else {
                    Self.logger.notice(
                        "warmup-sequence: standalone cleanup incomplete (cleanupOK=\(cleanupOK, privacy: .public), dismissed=\(isDismissed(), privacy: .public))"
                    )
                    return
                }
                completedAllRequiredStages = true
            }

            let finalStage: Stage = needsCleanup ? .cleanup : .speech
            self.updatePhase(.completed(
                includesBothStages: includesBoth,
                finalStage: finalStage,
                completedAt: Date()
            ))
            let beat = includesBoth ? twoStageCompletionBeat : singleStageCompletionBeat
            if beat > .zero {
                try? await Task.sleep(for: beat)
            }
            Self.logger.notice(
                "warmup-sequence: finished (both=\(includesBoth, privacy: .public), final=\(finalStage == .cleanup ? "cleanup" : "speech", privacy: .public))"
            )
        }
    }

    private func updatePhase(_ next: Phase) {
        guard phase != next else { return }
        phase = next
        for observer in observers.values {
            observer(next)
        }
    }
}

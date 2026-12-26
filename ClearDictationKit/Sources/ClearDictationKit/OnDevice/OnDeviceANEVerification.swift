import CoreML
import Darwin
import Foundation
import os

/// Three-way result of inspecting a compiled Core ML model's `MLComputePlan`.
///
/// Only `.unsupported` represents an affirmative Core ML compute plan preferring non-ANE execution.
/// Load failures, cancellations, missing operation metadata, or zero estimated cost return
/// `.inconclusive` so callers never wipe valid markers or permanently lock out a model on transient errors.
public enum NeuralEngineComputePlanResult: Equatable, Sendable {
    case supported
    case inconclusive(String)
    case unsupported(String)
}

/// Shared Core ML `MLComputePlan` inspector preserving model-specific placement policies:
/// - Cohere Nano: encoder ops weighted `>= 50%` on Neural Engine.
/// - Clear Local: strict `100%` Neural Engine across executable ops in `decode` (and `prefill` when expected/present).
public enum NeuralEngineComputePlanInspector {
    /// Policy version baked into persisted negative `.unsupported` plan markers so stricter or
    /// updated verification rules automatically re-evaluate on upgrade.
    public static let policyVersion = "v1"

    /// Default retry backoff for transient `MLComputePlan.load` failures (e.g. `aned` waking a
    /// parked `ANECompilerService` XPC process that immediately hits its idle Jetsam limit with
    /// `NSCocoaErrorDomain Code=4097` — `launchd` finishes reaping the dead PID within ~1 s so
    /// the next attempt spawns a fresh `ANECompilerService`).
    public static let defaultLoadRetryDelays: [Duration] = [
        .milliseconds(1500),
        .milliseconds(3000),
    ]

    private static let logger = Logger(subsystem: "wehbellc.ClearDictation", category: "ANEVerification")

    /// Formats a Core ML / XPC error with its domain, code, and underlying error chain so logs
    /// and diagnostics retain actionable details (e.g. `NSCocoaErrorDomain:4097`).
    public static func formatLoadError(_ error: Error) -> String {
        let nsError = error as NSError
        var description = "\(nsError.localizedDescription) [\(nsError.domain):\(nsError.code)]"
        if let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? NSError {
            description += " (underlying: \(underlying.domain):\(underlying.code) \(underlying.localizedDescription))"
        }
        return description
    }

    internal enum SingleProbeOutcome: Equatable, Sendable {
        case inspected(result: NeuralEngineComputePlanResult, functionNames: Set<String>)
        case loadFailed(String)
        case cancelled
    }

    /// Runs a single-function `MLComputePlan` probe with bounded retries strictly on transient
    /// `.loadFailed` outcomes. Affirmative `.unsupported`, `.supported`, post-load `.inconclusive`,
    /// and cancellations return immediately without retrying.
    internal static func probeWithLoadRetry(
        label: String,
        retryDelays: [Duration] = defaultLoadRetryDelays,
        probe: () async -> SingleProbeOutcome
    ) async -> SingleProbeOutcome {
        let maxAttempts = 1 + retryDelays.count
        var attempt = 0
        while true {
            guard !Task.isCancelled else { return .cancelled }
            let outcome = await probe()
            switch outcome {
            case .inspected, .cancelled:
                return outcome
            case .loadFailed(let detail):
                guard attempt < retryDelays.count else {
                    logger.error("MLComputePlan \(label, privacy: .public) failed after \(maxAttempts) attempt(s): \(detail, privacy: .public)")
                    return .loadFailed(detail)
                }
                let delay = retryDelays[attempt]
                attempt += 1
                logger.warning("MLComputePlan \(label, privacy: .public) transient load failure on attempt \(attempt)/\(maxAttempts); retrying after backoff: \(detail, privacy: .public)")
                if delay > .zero {
                    do {
                        try await Task.sleep(for: delay)
                    } catch {
                        return .cancelled
                    }
                }
            }
        }
    }

    /// Pure Cohere encoder placement evaluator (exposed for deterministic unit testing).
    public static func evaluateCohereEncoderMetrics(
        neuralWeight: Double,
        missingUsageWeight: Double,
        totalWeight: Double,
        executableOps: Int,
        missingCostOps: Int
    ) -> NeuralEngineComputePlanResult {
        guard totalWeight > 0 else {
            return .inconclusive("zero estimated cost")
        }
        if neuralWeight / totalWeight >= 0.5 {
            return .supported
        }
        if (neuralWeight + missingUsageWeight) / totalWeight >= 0.5 {
            return .inconclusive("incomplete compute plan metadata")
        }
        if executableOps > 0 && missingCostOps > 0 && Double(missingCostOps) / Double(executableOps) >= 0.25 {
            return .inconclusive("incomplete cost metadata (\(missingCostOps)/\(executableOps) ops)")
        }
        let pct = Int(((neuralWeight / totalWeight) * 100).rounded())
        return .unsupported("encoder preferred non-ANE compute (\(pct)% ANE)")
    }

    public static func verifyCohereEncoder(
        at encoderURL: URL,
        retryDelays: [Duration] = defaultLoadRetryDelays
    ) async -> NeuralEngineComputePlanResult {
        guard !Task.isCancelled else { return .inconclusive("cancelled") }
        let outcome = await probeWithLoadRetry(label: "cohere-encoder", retryDelays: retryDelays) {
            guard !Task.isCancelled else { return .cancelled }
            let config = MLModelConfiguration()
            config.computeUnits = .cpuAndNeuralEngine
            var loadedPlan: MLComputePlan?
            do {
                loadedPlan = try await MLComputePlan.load(contentsOf: encoderURL, configuration: config)
            } catch is CancellationError {
                return .cancelled
            } catch {
                return .loadFailed(formatLoadError(error))
            }
            guard !Task.isCancelled else {
                autoreleasepool { loadedPlan = nil }
                return .cancelled
            }
            return autoreleasepool {
                defer { loadedPlan = nil }
                guard let plan = loadedPlan, case .program(let program) = plan.modelStructure else {
                    return .inspected(result: .inconclusive("unexpected model structure"), functionNames: [])
                }

                var neuralWeight = 0.0
                var missingUsageWeight = 0.0
                var totalWeight = 0.0
                var executableOps = 0
                var missingCostOps = 0
                func walk(_ block: MLModelStructure.Program.Block) {
                    for operation in block.operations {
                        let opName = operation.operatorName
                        let isExecutable = opName != "const" && !opName.contains("constexpr")
                        if isExecutable {
                            executableOps += 1
                        }
                        let cost = plan.estimatedCost(of: operation)
                        if isExecutable && cost == nil {
                            missingCostOps += 1
                        }
                        let weight = cost?.weight ?? 0
                        totalWeight += weight
                        if let usage = plan.deviceUsage(for: operation) {
                            if case .neuralEngine = usage.preferred {
                                neuralWeight += weight
                            }
                        } else {
                            missingUsageWeight += weight
                        }
                        for sub in operation.blocks {
                            walk(sub)
                        }
                    }
                }
                for (_, function) in program.functions {
                    walk(function.block)
                }

                let evaluated = evaluateCohereEncoderMetrics(
                    neuralWeight: neuralWeight,
                    missingUsageWeight: missingUsageWeight,
                    totalWeight: totalWeight,
                    executableOps: executableOps,
                    missingCostOps: missingCostOps
                )
                return .inspected(result: evaluated, functionNames: Set(program.functions.keys))
            }
        }

        switch outcome {
        case .cancelled:
            return .inconclusive("cancelled")
        case .loadFailed(let detail):
            return .inconclusive("plan load failed: \(detail)")
        case .inspected(let result, _):
            return result
        }
    }

    internal static func verifyLocalCleanupWithProbe(
        expectsPrefill: Bool,
        retryDelays: [Duration] = defaultLoadRetryDelays,
        probe: @Sendable (String?) async -> SingleProbeOutcome
    ) async -> NeuralEngineComputePlanResult {
        guard !Task.isCancelled else { return .inconclusive("cancelled") }

        func inspectWithRetry(functionName: String?) async -> SingleProbeOutcome {
            let label = "clear-local-\(functionName ?? "default")"
            return await probeWithLoadRetry(label: label, retryDelays: retryDelays) {
                await probe(functionName)
            }
        }

        func inspectMultiFunction(expectsPrefill: Bool) async -> NeuralEngineComputePlanResult {
            switch await inspectWithRetry(functionName: "decode") {
            case .cancelled:
                return .inconclusive("cancelled")
            case .loadFailed(let detail):
                return .inconclusive("decode plan load failed: \(detail)")
            case .inspected(let decodeResult, let names):
                switch decodeResult {
                case .unsupported, .inconclusive:
                    return decodeResult
                case .supported:
                    // Core ML's single-function `MLComputePlan.load` for `functionName = "decode"`
                    // may populate `program.functions` with only `"decode"`. Always probe `"prefill"`
                    // directly when expected or advertised rather than rejecting on `names`.
                    if expectsPrefill || names.contains("prefill") {
                        switch await inspectWithRetry(functionName: "prefill") {
                        case .cancelled:
                            return .inconclusive("cancelled")
                        case .loadFailed(let detail):
                            return .inconclusive("prefill plan load failed: \(detail)")
                        case .inspected(let prefillResult, _):
                            return prefillResult
                        }
                    }
                    return .supported
                }
            }
        }

        // Multi-function bundles (v2/v3/v4) declare `prefill` in `meta.json` and have no default
        // function, so probe `decode` directly instead of triggering an expected base-config throw.
        if expectsPrefill {
            return await inspectMultiFunction(expectsPrefill: true)
        }

        // Avoid retrying base `nil` lookup on a multi-function bundle without a default function:
        // a single probe immediately falls back to `decode` + `prefill` (each with full retry).
        switch await probe(nil) {
        case .cancelled:
            return .inconclusive("cancelled")
        case .loadFailed:
            // Multi-function bundle without a default function: inspect `decode` (and `prefill` if present).
            return await inspectMultiFunction(expectsPrefill: false)
        case .inspected(let baseResult, let names):
            if names.contains("decode") {
                return await inspectMultiFunction(expectsPrefill: names.contains("prefill"))
            }
            return baseResult
        }
    }

    private static func verifyLocalCleanupProgram(
        plan: MLComputePlan,
        program: MLModelStructure.Program,
        functionName: String?
    ) -> NeuralEngineComputePlanResult {
        let targetFunctions: [MLModelStructure.Program.Function]
        if let functionName {
            guard let fn = program.functions[functionName] else {
                return .unsupported("missing required function \(functionName)")
            }
            targetFunctions = [fn]
        } else {
            guard !program.functions.isEmpty else {
                return .inconclusive("empty program functions")
            }
            targetFunctions = Array(program.functions.values)
        }

        var executableOps = 0
        var missingUsageOps = 0
        var nonNeuralOps = 0
        func walk(_ block: MLModelStructure.Program.Block) {
            for operation in block.operations {
                let opName = operation.operatorName
                if opName != "const" && !opName.contains("constexpr") {
                    executableOps += 1
                    if let usage = plan.deviceUsage(for: operation) {
                        if case .neuralEngine = usage.preferred {
                            // Planned strictly on Neural Engine.
                        } else {
                            nonNeuralOps += 1
                        }
                    } else {
                        missingUsageOps += 1
                    }
                }
                for sub in operation.blocks {
                    walk(sub)
                }
            }
        }
        for fn in targetFunctions {
            walk(fn.block)
        }

        if nonNeuralOps > 0 {
            let label = functionName ?? "default"
            return .unsupported("\(label) planned \(nonNeuralOps)/\(executableOps) ops off Neural Engine")
        }
        if executableOps == 0 {
            return .inconclusive("zero executable ops")
        }
        if missingUsageOps > 0 {
            let label = functionName ?? "default"
            return .inconclusive("\(label) missing device usage for \(missingUsageOps) ops")
        }
        return .supported
    }

    public static func verifyLocalCleanupModel(
        at modelURL: URL,
        expectsPrefill: Bool,
        retryDelays: [Duration] = defaultLoadRetryDelays
    ) async -> NeuralEngineComputePlanResult {
        // Scope and release each `MLComputePlan` strictly inside an `autoreleasepool` so its MIL
        // AST deallocates immediately on cooperative worker threads before probing the next function.
        return await verifyLocalCleanupWithProbe(
            expectsPrefill: expectsPrefill,
            retryDelays: retryDelays
        ) { functionName in
            guard !Task.isCancelled else { return .cancelled }
            let config = MLModelConfiguration()
            config.computeUnits = .cpuAndNeuralEngine
            if let functionName {
                config.functionName = functionName
            }
            var loadedPlan: MLComputePlan?
            do {
                loadedPlan = try await MLComputePlan.load(contentsOf: modelURL, configuration: config)
            } catch is CancellationError {
                return .cancelled
            } catch {
                return .loadFailed(formatLoadError(error))
            }
            guard !Task.isCancelled else {
                autoreleasepool { loadedPlan = nil }
                return .cancelled
            }
            return autoreleasepool {
                defer { loadedPlan = nil }
                guard let plan = loadedPlan, case .program(let program) = plan.modelStructure else {
                    return .inspected(result: .inconclusive("unexpected model structure"), functionNames: [])
                }
                let names = Set(program.functions.keys)
                let result = verifyLocalCleanupProgram(plan: plan, program: program, functionName: functionName)
                return .inspected(result: result, functionNames: names)
            }
        }
    }
}

public enum NeuralEnginePlacementModelKind: String, Equatable, Sendable {
    case cohereNano
    case localCleanup
}

public enum NeuralEngineAcceptanceSource: String, Equatable, Sendable {
    case simulatorOrMacOS
    case ledgerDelta
    case trustedPlanZeroLedger
    case isolatedFloor
    case coResidentFloor
}

public enum NeuralEngineInconclusiveReason: String, Equatable, Sendable {
    case taskInfoUnavailable
    case zeroLedgerOnActiveOS
    case ambiguousLedger
    case computePlanUnavailable
}

public enum NeuralEnginePlacementDecision: Equatable, Sendable {
    case accepted(NeuralEngineAcceptanceSource)
    case needsPeerEvictionRetry
    case needsComputePlan
    case inconclusive(NeuralEngineInconclusiveReason)

    public var isAccepted: Bool {
        if case .accepted = self { return true }
        return false
    }
}

/// Pure, deterministic evaluator for post-load Neural Engine placement across Cohere Nano and Clear Local.
///
/// Design invariants:
/// - Positive `ledger_tag_neural_nofootprint` delta (`>= minDelta`) under serialized loading is an
///   immediate fast-path acceptance (recording runtime ledger evidence separately from `MLComputePlan`).
/// - Zero-ledger acceptance (`after.neural == 0` with trusted `MLComputePlan`) is permitted ONLY when
///   this OS has never reported a non-zero neural ledger, preventing a CPU fallback after peer eviction
///   (`426 -> 426` -> evict peer -> `0 -> 0`) from being falsely accepted.
/// - Non-zero ambiguous deltas (delayed peer drain `2261 -> 426` or E5RT surface reuse `426 -> 426` /
///   `2261 -> 2261`) require verified evidence (`planVerified || runtimeVerified`) plus model-specific
///   residency floors; when an idle peer makes attribution ambiguous, callers evict the idle peer and
///   run one controlled retry.
/// - Failed `task_info` sampling (`!hasTaskVMInfo`) always returns `.inconclusive`, never faking a
///   zero ledger or a positive delta.
public enum NeuralEnginePlacementVerifier {
    public static func evaluate(
        model: NeuralEnginePlacementModelKind,
        before: CohereNanoModelStore.KeyboardMemorySnapshot,
        after: CohereNanoModelStore.KeyboardMemorySnapshot,
        minDelta: UInt64,
        isolatedFloor: UInt64,
        coResidentFloor: UInt64?,
        peerResident: Bool,
        peerIsIdle: Bool,
        peerRecentlyEvicted: Bool = false,
        hasTrustedPlan: Bool,
        hasRuntimeVerification: Bool,
        observedNonZeroLedgerOnOS: Bool,
        allowOnDemandComputePlan: Bool,
        enforceOnHardware: Bool = {
            #if os(macOS) || targetEnvironment(simulator)
            return false
            #else
            return true
            #endif
        }()
    ) -> NeuralEnginePlacementDecision {
        guard enforceOnHardware else {
            return .accepted(.simulatorOrMacOS)
        }
        guard before.hasTaskVMInfo, after.hasTaskVMInfo else {
            return .inconclusive(.taskInfoUnavailable)
        }

        if after.neural >= before.neural, (after.neural - before.neural) >= minDelta {
            return .accepted(.ledgerDelta)
        }

        if after.neural == 0 {
            if observedNonZeroLedgerOnOS || before.neural > 0 {
                return .inconclusive(.zeroLedgerOnActiveOS)
            }
            if hasTrustedPlan {
                return .accepted(.trustedPlanZeroLedger)
            }
            return allowOnDemandComputePlan ? .needsComputePlan : .inconclusive(.computePlanUnavailable)
        }

        let hasEvidence = hasTrustedPlan || hasRuntimeVerification
        if !peerResident {
            // If an idle peer was just evicted and the neural ledger BEFORE this attempt still
            // sat at or above our isolated floor without growing by `minDelta`, those bytes may
            // be lingering draining peer allocations — never authorize a potential CPU fallback.
            if peerRecentlyEvicted && before.neural >= isolatedFloor {
                return .inconclusive(.ambiguousLedger)
            }
            if after.neural >= isolatedFloor {
                if hasEvidence {
                    return .accepted(.isolatedFloor)
                }
                return allowOnDemandComputePlan ? .needsComputePlan : .inconclusive(.computePlanUnavailable)
            }
            return .inconclusive(.ambiguousLedger)
        }

        if let coResidentFloor, hasEvidence, after.neural >= coResidentFloor {
            return .accepted(.coResidentFloor)
        }
        if peerIsIdle {
            return .needsPeerEvictionRetry
        }
        return .inconclusive(.ambiguousLedger)
    }
}

/// Process-wide lightweight coordinator for heavyweight on-device Core ML models (`Cohere Nano` and
/// `Clear Local`) sharing the keyboard extension's memory budget and Neural Engine ledger.
///
/// Deadlock & concurrency invariants:
/// - Residency, active-inference counts, owner epochs, and `isLoadInFlight` live in an
///   `OSAllocatedUnfairLock` so synchronous reads from `@MainActor`, actors, and worker tasks never block.
/// - `withSerializedLoad` serializes ONLY heavyweight model loads (FIFO with cancellation support).
///   `evictNow()`, `handleMemoryWarning()`, and `evictIfIdle` NEVER acquire `withSerializedLoad`, and
///   `@MainActor` NEVER awaits `withSerializedLoad`.
/// - 60 s idle eviction timers check `isLoadInFlight` and defer instead of dropping 1.8 GB from the
///   process-wide Neural Engine ledger mid-peer-load.
public final class OnDeviceModelCoordinator: Sendable {
    public enum ModelID: String, Hashable, Sendable {
        case cohereKeyboard
        case cohereBatch
        case localCleanup
    }

    public struct PeerStatus: Equatable, Sendable {
        public let resident: Bool
        public let allIdle: Bool

        public init(resident: Bool, allIdle: Bool) {
            self.resident = resident
            self.allIdle = allIdle
        }
    }

    public static let shared = OnDeviceModelCoordinator()
    private static let observedNonZeroLedgerOSKey = "cleardictation.ane.observedNonZeroLedgerOS"

    private struct PeerState {
        var isResident = false
        var activeInferenceCount = 0
        var evictIfIdle: (@Sendable () async -> Bool)?
    }

    private struct LoadWaiter {
        let id: UUID
        let continuation: CheckedContinuation<Void, Error>
    }

    private struct State {
        var peers: [ModelID: PeerState] = [:]
        var isLoadLocked = false
        var loadWaiters: [LoadWaiter] = []
        var nextOwnerEpoch: UInt64 = 0
        var activeOwnerEpoch: UInt64 = 0
        var observedNonZeroLedgerOSInProcess: String?
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    public init() {}

    public var isLoadInFlight: Bool {
        state.withLock { $0.isLoadLocked }
    }

    public func registerEvictor(
        for id: ModelID,
        evictIfIdle: @escaping @Sendable () async -> Bool
    ) {
        state.withLock { state in
            var peer = state.peers[id] ?? PeerState()
            peer.evictIfIdle = evictIfIdle
            state.peers[id] = peer
        }
    }

    public func setResident(_ resident: Bool, for id: ModelID) {
        state.withLock { state in
            var peer = state.peers[id] ?? PeerState()
            peer.isResident = resident
            state.peers[id] = peer
        }
    }

    public func isResident(_ id: ModelID) -> Bool {
        state.withLock { $0.peers[id]?.isResident ?? false }
    }

    public func beginInference(for id: ModelID) {
        state.withLock { state in
            var peer = state.peers[id] ?? PeerState()
            peer.activeInferenceCount += 1
            state.peers[id] = peer
        }
    }

    public func endInference(for id: ModelID) {
        state.withLock { state in
            var peer = state.peers[id] ?? PeerState()
            peer.activeInferenceCount = max(0, peer.activeInferenceCount - 1)
            state.peers[id] = peer
        }
    }

    public func peerStatus(excluding id: ModelID) -> PeerStatus {
        state.withLock { state in
            var anyResident = false
            var allIdle = true
            for (peerID, peer) in state.peers where peerID != id {
                if peer.isResident || peer.activeInferenceCount > 0 {
                    anyResident = true
                    if peer.activeInferenceCount > 0 {
                        allIdle = false
                    }
                }
            }
            return PeerStatus(resident: anyResident, allIdle: anyResident ? allIdle : true)
        }
    }

    /// Evicts any resident, idle peer models without holding the coordinator lock across awaits.
    @discardableResult
    public func evictIdlePeers(excluding id: ModelID) async -> Bool {
        let evictors: [@Sendable () async -> Bool] = state.withLock { state in
            state.peers.compactMap { peerID, peer in
                guard peerID != id, peer.isResident, peer.activeInferenceCount == 0 else {
                    return nil
                }
                return peer.evictIfIdle
            }
        }
        var evictedAny = false
        for evictor in evictors {
            if await evictor() {
                evictedAny = true
            }
        }
        return evictedAny
    }

    /// FIFO async serialization gate strictly for heavyweight Core ML model loads.
    public func withSerializedLoad<T: Sendable>(
        _ operation: @Sendable () async throws -> T
    ) async throws -> T {
        try await acquireLoadLock()
        defer { releaseLoadLock() }
        try Task.checkCancellation()
        return try await operation()
    }

    private func acquireLoadLock() async throws {
        try Task.checkCancellation()
        let acquiredImmediately = state.withLock { state -> Bool in
            guard !state.isLoadLocked else { return false }
            state.isLoadLocked = true
            return true
        }
        if acquiredImmediately {
            return
        }

        let waiterID = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                let outcome: Int = state.withLock { state in
                    if Task.isCancelled {
                        return -1
                    }
                    if !state.isLoadLocked {
                        state.isLoadLocked = true
                        return 1
                    }
                    state.loadWaiters.append(LoadWaiter(id: waiterID, continuation: continuation))
                    return 0
                }
                if outcome == 1 {
                    continuation.resume()
                } else if outcome == -1 {
                    continuation.resume(throwing: CancellationError())
                }
            }
        } onCancel: {
            let cancelled: CheckedContinuation<Void, Error>? = state.withLock { state in
                guard let idx = state.loadWaiters.firstIndex(where: { $0.id == waiterID }) else {
                    return nil
                }
                return state.loadWaiters.remove(at: idx).continuation
            }
            cancelled?.resume(throwing: CancellationError())
        }
    }

    private func releaseLoadLock() {
        let nextContinuation: CheckedContinuation<Void, Error>? = state.withLock { state in
            if !state.loadWaiters.isEmpty {
                return state.loadWaiters.removeFirst().continuation
            }
            state.isLoadLocked = false
            return nil
        }
        nextContinuation?.resume()
    }

    // MARK: - Owner Epoch Tracking (Teardown Eviction Guard)

    public func claimNextOwnerEpoch() -> UInt64 {
        state.withLock { state in
            state.nextOwnerEpoch &+= 1
            if state.nextOwnerEpoch == 0 {
                state.nextOwnerEpoch = 1
            }
            state.activeOwnerEpoch = state.nextOwnerEpoch
            return state.activeOwnerEpoch
        }
    }

    public func activateOwnerEpoch(_ epoch: UInt64) {
        state.withLock { state in
            state.activeOwnerEpoch = epoch
            if epoch > state.nextOwnerEpoch {
                state.nextOwnerEpoch = epoch
            }
        }
    }

    public func currentOwnerEpoch() -> UInt64 {
        state.withLock { $0.activeOwnerEpoch }
    }

    public func isCurrentOwnerEpoch(_ epoch: UInt64) -> Bool {
        state.withLock { $0.activeOwnerEpoch == epoch }
    }

    /// Bounded post-eviction resample giving `aned` time to finish asynchronous Neural Engine
    /// surface reclamation (which can drain a 2.3 GB peer in multiple chunks over ~150–300 ms)
    /// before measuring a retry load. Exits immediately once `neural < targetFloor`.
    public static func waitForNeuralDrain(
        targetFloor: UInt64,
        neuralBeforeEvict: UInt64,
        minDrop: UInt64,
        maxAttempts: Int = 10,
        interval: Duration = .milliseconds(75),
        sample: @Sendable () -> CohereNanoModelStore.KeyboardMemorySnapshot = { .current() }
    ) async {
        guard maxAttempts > 0 else { return }
        _ = (neuralBeforeEvict, minDrop)
        for attempt in 0..<maxAttempts {
            if Task.isCancelled { return }
            let snap = sample()
            if !snap.hasTaskVMInfo { return }
            if snap.neural < targetFloor {
                return
            }
            if attempt + 1 < maxAttempts, interval > .zero {
                try? await Task.sleep(for: interval)
            }
        }
    }

    // MARK: - Monotonic Non-Zero Neural Ledger Tracking

    public func recordNeuralLedgerObservation(
        _ neuralBytes: UInt64,
        hasTaskVMInfo: Bool = true,
        osVersion: String = ProcessInfo.processInfo.operatingSystemVersionString,
        defaults: UserDefaults? = nil
    ) {
        guard hasTaskVMInfo, neuralBytes > 0 else { return }
        let shouldPersist = state.withLock { state -> Bool in
            guard state.observedNonZeroLedgerOSInProcess != osVersion else { return false }
            state.observedNonZeroLedgerOSInProcess = osVersion
            return true
        }
        if shouldPersist {
            let store = defaults ?? (UserDefaults(suiteName: ClearDictationConstants.appGroupID) ?? .standard)
            if store.string(forKey: Self.observedNonZeroLedgerOSKey) != osVersion {
                store.set(osVersion, forKey: Self.observedNonZeroLedgerOSKey)
            }
        }
    }

    public func hasObservedNonZeroNeuralLedger(
        osVersion: String = ProcessInfo.processInfo.operatingSystemVersionString,
        defaults: UserDefaults? = nil
    ) -> Bool {
        if state.withLock({ $0.observedNonZeroLedgerOSInProcess == osVersion }) {
            return true
        }
        let store = defaults ?? (UserDefaults(suiteName: ClearDictationConstants.appGroupID) ?? .standard)
        if store.string(forKey: Self.observedNonZeroLedgerOSKey) == osVersion {
            state.withLock { $0.observedNonZeroLedgerOSInProcess = osVersion }
            return true
        }
        return false
    }

    public static func formatSignedDeltaMiB(before: UInt64, after: UInt64) -> String {
        let beforeMiB = Int64(before >> 20)
        let afterMiB = Int64(after >> 20)
        let diff = afterMiB - beforeMiB
        return diff >= 0 ? "+\(diff)" : "\(diff)"
    }
}

/// Cross-process mutual-exclusion lease coordinating heavy one-time `ANECompilerService` compiles
/// across the keyboard extension (Clear Cleanup background `prefill`) and companion app (Clear
/// Speech cold pronunciation compile).
///
/// Uses a microsecond-duration `flock` ONLY for the atomic read/check/write of the lease file —
/// never held across `MLModel(contentsOf:)` or background suspension (avoiding iOS `0xdead10cc`
/// watchdog terminations) — while giving simultaneous starts a single deterministic kernel-atomic
/// winner and auto-expiring after `defaultTTL` (90 s) if a holder is Jetsam-killed.
public enum OnDeviceANECompileLease {
    public enum Owner: String, Codable, Equatable, Sendable {
        case keyboardPrefill
        case companionSpeech
    }

    public struct Token: Equatable, Sendable {
        public let id: UUID
        public let owner: Owner
        public let directory: URL

        public init(
            id: UUID = UUID(),
            owner: Owner,
            directory: URL = CohereNanoModelStore.modelsRoot
        ) {
            self.id = id
            self.owner = owner
            self.directory = directory
        }
    }

    private struct Record: Codable, Equatable {
        let id: UUID
        let owner: Owner
        let expiresAt: TimeInterval
    }

    public static let defaultTTL: TimeInterval = 90
    private static let lockFilename = ".ane-compile-lease.lock"
    private static let recordFilename = ".ane-compile-lease.json"

    public static func tryAcquire(
        owner: Owner,
        ttl: TimeInterval = defaultTTL,
        now: Date = Date(),
        directory: URL = CohereNanoModelStore.modelsRoot
    ) -> Token? {
        withShortFileLock(in: directory) { recordURL in
            let nowEpoch = now.timeIntervalSince1970
            if let existing = readRecord(at: recordURL), existing.expiresAt > nowEpoch {
                return nil
            }
            let token = Token(id: UUID(), owner: owner, directory: directory)
            let record = Record(id: token.id, owner: owner, expiresAt: nowEpoch + ttl)
            guard writeRecord(record, to: recordURL) else {
                return nil
            }
            return token
        } ?? nil
    }

    public static func release(_ token: Token) {
        _ = withShortFileLock(in: token.directory) { recordURL in
            guard let existing = readRecord(at: recordURL), existing.id == token.id else {
                return
            }
            try? FileManager.default.removeItem(at: recordURL)
        }
    }

    public static func activeOwner(
        now: Date = Date(),
        directory: URL = CohereNanoModelStore.modelsRoot
    ) -> Owner? {
        withShortFileLock(in: directory) { recordURL in
            guard let existing = readRecord(at: recordURL),
                  existing.expiresAt > now.timeIntervalSince1970 else {
                return nil
            }
            return existing.owner
        } ?? nil
    }

    public static func clear(directory: URL = CohereNanoModelStore.modelsRoot) {
        _ = withShortFileLock(in: directory) { recordURL in
            try? FileManager.default.removeItem(at: recordURL)
        }
    }

    private static func withShortFileLock<T>(
        in directory: URL,
        _ body: (URL) -> T
    ) -> T? {
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        } catch {
            return nil
        }
        let lockURL = directory.appendingPathComponent(lockFilename, isDirectory: false)
        let recordURL = directory.appendingPathComponent(recordFilename, isDirectory: false)
        let fd = open(lockURL.path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        while flock(fd, LOCK_EX) != 0 {
            guard errno == EINTR else { return nil }
        }
        defer { _ = flock(fd, LOCK_UN) }
        return body(recordURL)
    }

    private static func readRecord(at url: URL) -> Record? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(Record.self, from: data)
    }

    private static func writeRecord(_ record: Record, to url: URL) -> Bool {
        guard let data = try? JSONEncoder().encode(record) else { return false }
        do {
            try data.write(to: url, options: .atomic)
            return true
        } catch {
            return false
        }
    }
}

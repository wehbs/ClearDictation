import Foundation
import Testing
@testable import ClearDictationKit

@Suite("OnDevice ANE Verification & Model Coordinator")
struct OnDeviceANEVerificationTests {
    private static func snapshot(
        footprintMiB: UInt64 = 80,
        availableMiB: UInt64 = 90,
        neuralMiB: UInt64,
        hasTaskVMInfo: Bool = true
    ) -> CohereNanoModelStore.KeyboardMemorySnapshot {
        CohereNanoModelStore.KeyboardMemorySnapshot(
            footprint: footprintMiB << 20,
            available: availableMiB << 20,
            neural: neuralMiB << 20,
            hasTaskVMInfo: hasTaskVMInfo
        )
    }

    @Test("Cohere Nano accepts post-eviction drain (2261->426), surface reuse (426->426), and iOS-update runtime token, while rejecting ambiguous tiny allocations")
    func cohereNanoPlacementMatrix() {
        let minDelta = CohereNanoModelStore.minimumNeuralEngineLedgerDelta
        let isolatedFloor = CohereNanoModelStore.minimumIsolatedNeuralBytes

        // 1. Clean cold/warm load: 0 -> 426 MiB passes via fast-path ledger delta.
        #expect(NeuralEnginePlacementVerifier.evaluate(
            model: .cohereNano,
            before: Self.snapshot(neuralMiB: 0),
            after: Self.snapshot(neuralMiB: 426),
            minDelta: minDelta,
            isolatedFloor: isolatedFloor,
            coResidentFloor: nil,
            peerResident: false,
            peerIsIdle: true,
            hasTrustedPlan: false,
            hasRuntimeVerification: false,
            observedNonZeroLedgerOnOS: true,
            allowOnDemandComputePlan: true,
            enforceOnHardware: true
        ) == .accepted(.ledgerDelta))

        // 2. Real iPhone Duo incident: Clear Local drained mid-load (2261 -> 426 MiB) with verified plan.
        #expect(NeuralEnginePlacementVerifier.evaluate(
            model: .cohereNano,
            before: Self.snapshot(neuralMiB: 2261),
            after: Self.snapshot(neuralMiB: 426),
            minDelta: minDelta,
            isolatedFloor: isolatedFloor,
            coResidentFloor: nil,
            peerResident: false,
            peerIsIdle: true,
            hasTrustedPlan: true,
            hasRuntimeVerification: false,
            observedNonZeroLedgerOnOS: true,
            allowOnDemandComputePlan: true,
            enforceOnHardware: true
        ) == .accepted(.isolatedFloor))

        // 3. E5RT surface reuse (426 -> 426 MiB) with verified plan -> accepted.
        #expect(NeuralEnginePlacementVerifier.evaluate(
            model: .cohereNano,
            before: Self.snapshot(neuralMiB: 426),
            after: Self.snapshot(neuralMiB: 426),
            minDelta: minDelta,
            isolatedFloor: isolatedFloor,
            coResidentFloor: nil,
            peerResident: false,
            peerIsIdle: true,
            hasTrustedPlan: true,
            hasRuntimeVerification: false,
            observedNonZeroLedgerOnOS: true,
            allowOnDemandComputePlan: true,
            enforceOnHardware: true
        ) == .accepted(.isolatedFloor))

        // 4. Overnight iOS update (keyboard-only user with runtime ledger verification, no companion plan yet).
        #expect(NeuralEnginePlacementVerifier.evaluate(
            model: .cohereNano,
            before: Self.snapshot(neuralMiB: 426),
            after: Self.snapshot(neuralMiB: 426),
            minDelta: minDelta,
            isolatedFloor: isolatedFloor,
            coResidentFloor: nil,
            peerResident: false,
            peerIsIdle: true,
            hasTrustedPlan: false,
            hasRuntimeVerification: true,
            observedNonZeroLedgerOnOS: true,
            allowOnDemandComputePlan: true,
            enforceOnHardware: true
        ) == .accepted(.isolatedFloor))

        // 5. Neither plan nor runtime token yet on 426 -> 426 triggers on-demand compute plan.
        #expect(NeuralEnginePlacementVerifier.evaluate(
            model: .cohereNano,
            before: Self.snapshot(neuralMiB: 426),
            after: Self.snapshot(neuralMiB: 426),
            minDelta: minDelta,
            isolatedFloor: isolatedFloor,
            coResidentFloor: nil,
            peerResident: false,
            peerIsIdle: true,
            hasTrustedPlan: false,
            hasRuntimeVerification: false,
            observedNonZeroLedgerOnOS: true,
            allowOnDemandComputePlan: true,
            enforceOnHardware: true
        ) == .needsComputePlan)

        // 6. Idle Clear Local still resident (2261 -> 2261) cannot attribute ANE to Cohere -> evict idle peer & retry.
        #expect(NeuralEnginePlacementVerifier.evaluate(
            model: .cohereNano,
            before: Self.snapshot(neuralMiB: 2261),
            after: Self.snapshot(neuralMiB: 2261),
            minDelta: minDelta,
            isolatedFloor: isolatedFloor,
            coResidentFloor: nil,
            peerResident: true,
            peerIsIdle: true,
            hasTrustedPlan: true,
            hasRuntimeVerification: true,
            observedNonZeroLedgerOnOS: true,
            allowOnDemandComputePlan: true,
            enforceOnHardware: true
        ) == .needsPeerEvictionRetry)

        // 7. Busy peer resident with ambiguous delta -> inconclusive (never evicts busy peer, never falsely accepts).
        #expect(NeuralEnginePlacementVerifier.evaluate(
            model: .cohereNano,
            before: Self.snapshot(neuralMiB: 2261),
            after: Self.snapshot(neuralMiB: 2261),
            minDelta: minDelta,
            isolatedFloor: isolatedFloor,
            coResidentFloor: nil,
            peerResident: true,
            peerIsIdle: false,
            hasTrustedPlan: true,
            hasRuntimeVerification: true,
            observedNonZeroLedgerOnOS: true,
            allowOnDemandComputePlan: true,
            enforceOnHardware: true
        ) == .inconclusive(.ambiguousLedger))

        // 8. Tiny ambiguous delta (0 -> 10 MiB) fails even with a verified plan.
        #expect(NeuralEnginePlacementVerifier.evaluate(
            model: .cohereNano,
            before: Self.snapshot(neuralMiB: 0),
            after: Self.snapshot(neuralMiB: 10),
            minDelta: minDelta,
            isolatedFloor: isolatedFloor,
            coResidentFloor: nil,
            peerResident: false,
            peerIsIdle: true,
            hasTrustedPlan: true,
            hasRuntimeVerification: true,
            observedNonZeroLedgerOnOS: true,
            allowOnDemandComputePlan: true,
            enforceOnHardware: true
        ) == .inconclusive(.ambiguousLedger))
    }

    @Test("Clear Local accepts 2261->2261 co-resident and 1835->1835 isolated reuse, while blocking 426->426, 250->260, 0->50, and active-OS 0->0 CPU fallback")
    func clearLocalPlacementMatrix() {
        let minDelta = LocalCleanupModelStore.minimumNeuralEngineLedgerDelta
        let isolatedFloor = LocalCleanupModelStore.defaultIsolatedNeuralBytes // 600 MiB
        let coResidentFloor = LocalCleanupModelStore.coResidentNeuralFloor(isolatedFloor: isolatedFloor) // 1050 MiB
        #expect(isolatedFloor == 600 << 20)
        #expect(coResidentFloor == 1050 << 20)

        // 1. Co-resident surface reuse (2261 -> 2261) with Cohere resident passes in one pass (no pointless churn).
        #expect(NeuralEnginePlacementVerifier.evaluate(
            model: .localCleanup,
            before: Self.snapshot(neuralMiB: 2261),
            after: Self.snapshot(neuralMiB: 2261),
            minDelta: minDelta,
            isolatedFloor: isolatedFloor,
            coResidentFloor: coResidentFloor,
            peerResident: true,
            peerIsIdle: true,
            hasTrustedPlan: true,
            hasRuntimeVerification: false,
            observedNonZeroLedgerOnOS: true,
            allowOnDemandComputePlan: false,
            enforceOnHardware: true
        ) == .accepted(.coResidentFloor))

        // 2. Post-Cohere-eviction drain (2261 -> 1835) with no peer passes via isolated floor.
        #expect(NeuralEnginePlacementVerifier.evaluate(
            model: .localCleanup,
            before: Self.snapshot(neuralMiB: 2261),
            after: Self.snapshot(neuralMiB: 1835),
            minDelta: minDelta,
            isolatedFloor: isolatedFloor,
            coResidentFloor: coResidentFloor,
            peerResident: false,
            peerIsIdle: true,
            hasTrustedPlan: false,
            hasRuntimeVerification: true,
            observedNonZeroLedgerOnOS: true,
            allowOnDemandComputePlan: false,
            enforceOnHardware: true
        ) == .accepted(.isolatedFloor))

        // 3. Clear Local CPU fallback with idle Cohere resident (426 -> 426): requests peer eviction retry...
        #expect(NeuralEnginePlacementVerifier.evaluate(
            model: .localCleanup,
            before: Self.snapshot(neuralMiB: 426),
            after: Self.snapshot(neuralMiB: 426),
            minDelta: minDelta,
            isolatedFloor: isolatedFloor,
            coResidentFloor: coResidentFloor,
            peerResident: true,
            peerIsIdle: true,
            hasTrustedPlan: true,
            hasRuntimeVerification: true,
            observedNonZeroLedgerOnOS: true,
            allowOnDemandComputePlan: false,
            enforceOnHardware: true
        ) == .needsPeerEvictionRetry)

        // 4. ...and after Cohere is evicted, Clear Local CPU fallback (0 -> 0) MUST reject on an active-ledger OS!
        #expect(NeuralEnginePlacementVerifier.evaluate(
            model: .localCleanup,
            before: Self.snapshot(neuralMiB: 0),
            after: Self.snapshot(neuralMiB: 0),
            minDelta: minDelta,
            isolatedFloor: isolatedFloor,
            coResidentFloor: coResidentFloor,
            peerResident: false,
            peerIsIdle: true,
            hasTrustedPlan: true,
            hasRuntimeVerification: true,
            observedNonZeroLedgerOnOS: true,
            allowOnDemandComputePlan: false,
            enforceOnHardware: true
        ) == .inconclusive(.zeroLedgerOnActiveOS))

        // 5. Clear Local with only Cohere-sized residual ANE (426 -> 426, no peer) MUST reject (< 600 MiB).
        #expect(NeuralEnginePlacementVerifier.evaluate(
            model: .localCleanup,
            before: Self.snapshot(neuralMiB: 426),
            after: Self.snapshot(neuralMiB: 426),
            minDelta: minDelta,
            isolatedFloor: isolatedFloor,
            coResidentFloor: coResidentFloor,
            peerResident: false,
            peerIsIdle: true,
            hasTrustedPlan: true,
            hasRuntimeVerification: true,
            observedNonZeroLedgerOnOS: true,
            allowOnDemandComputePlan: false,
            enforceOnHardware: true
        ) == .inconclusive(.ambiguousLedger))

        // 6. Co-resident 250 -> 260 MiB (busy peer) and 0 -> 50 MiB (no peer) both reject even with verified plan.
        #expect(NeuralEnginePlacementVerifier.evaluate(
            model: .localCleanup,
            before: Self.snapshot(neuralMiB: 250),
            after: Self.snapshot(neuralMiB: 260),
            minDelta: minDelta,
            isolatedFloor: isolatedFloor,
            coResidentFloor: coResidentFloor,
            peerResident: true,
            peerIsIdle: false,
            hasTrustedPlan: true,
            hasRuntimeVerification: true,
            observedNonZeroLedgerOnOS: true,
            allowOnDemandComputePlan: false,
            enforceOnHardware: true
        ) == .inconclusive(.ambiguousLedger))

        #expect(NeuralEnginePlacementVerifier.evaluate(
            model: .localCleanup,
            before: Self.snapshot(neuralMiB: 0),
            after: Self.snapshot(neuralMiB: 50),
            minDelta: minDelta,
            isolatedFloor: isolatedFloor,
            coResidentFloor: coResidentFloor,
            peerResident: false,
            peerIsIdle: true,
            hasTrustedPlan: true,
            hasRuntimeVerification: true,
            observedNonZeroLedgerOnOS: true,
            allowOnDemandComputePlan: false,
            enforceOnHardware: true
        ) == .inconclusive(.ambiguousLedger))

        // 7. Genuine zero-ledger OS (never observed non-zero neural ledger) accepts 0 -> 0 ONLY with trusted plan.
        #expect(NeuralEnginePlacementVerifier.evaluate(
            model: .localCleanup,
            before: Self.snapshot(neuralMiB: 0),
            after: Self.snapshot(neuralMiB: 0),
            minDelta: minDelta,
            isolatedFloor: isolatedFloor,
            coResidentFloor: coResidentFloor,
            peerResident: false,
            peerIsIdle: true,
            hasTrustedPlan: true,
            hasRuntimeVerification: false,
            observedNonZeroLedgerOnOS: false,
            allowOnDemandComputePlan: false,
            enforceOnHardware: true
        ) == .accepted(.trustedPlanZeroLedger))

        #expect(NeuralEnginePlacementVerifier.evaluate(
            model: .localCleanup,
            before: Self.snapshot(neuralMiB: 0),
            after: Self.snapshot(neuralMiB: 0),
            minDelta: minDelta,
            isolatedFloor: isolatedFloor,
            coResidentFloor: coResidentFloor,
            peerResident: false,
            peerIsIdle: true,
            hasTrustedPlan: false,
            hasRuntimeVerification: true,
            observedNonZeroLedgerOnOS: false,
            allowOnDemandComputePlan: false,
            enforceOnHardware: true
        ) == .inconclusive(.computePlanUnavailable))

        // 8. Small dev LFM2 bundle clamps isolated floor proportionally and disables coResidentFloor below 500 MiB.
        let smallFloor = LocalCleanupModelStore.isolatedNeuralFloor(modelBytes: 300 << 20)
        #expect(smallFloor == 150 << 20)
        #expect(LocalCleanupModelStore.coResidentNeuralFloor(isolatedFloor: smallFloor) == nil)
    }

    @Test("Failed task_info returns inconclusive in ANE verifier and does not falsely trigger 131 MiB limit rejection")
    func failedTaskInfoHandling() {
        let failedPre = CohereNanoModelStore.KeyboardMemorySnapshot(
            footprint: 0,
            available: 90 << 20,
            neural: 0,
            hasTaskVMInfo: false
        )
        let validPost = Self.snapshot(footprintMiB: 80, availableMiB: 90, neuralMiB: 426, hasTaskVMInfo: true)
        let failedPost = CohereNanoModelStore.KeyboardMemorySnapshot(
            footprint: 0,
            available: 90 << 20,
            neural: 0,
            hasTaskVMInfo: false
        )

        #expect(NeuralEnginePlacementVerifier.evaluate(
            model: .cohereNano,
            before: failedPre,
            after: validPost,
            minDelta: CohereNanoModelStore.minimumNeuralEngineLedgerDelta,
            isolatedFloor: CohereNanoModelStore.minimumIsolatedNeuralBytes,
            coResidentFloor: nil,
            peerResident: false,
            peerIsIdle: true,
            hasTrustedPlan: true,
            hasRuntimeVerification: true,
            observedNonZeroLedgerOnOS: false,
            allowOnDemandComputePlan: true,
            enforceOnHardware: true
        ) == .inconclusive(.taskInfoUnavailable))

        #expect(NeuralEnginePlacementVerifier.evaluate(
            model: .localCleanup,
            before: Self.snapshot(neuralMiB: 0),
            after: failedPost,
            minDelta: LocalCleanupModelStore.minimumNeuralEngineLedgerDelta,
            isolatedFloor: LocalCleanupModelStore.defaultIsolatedNeuralBytes,
            coResidentFloor: LocalCleanupModelStore.coResidentNeuralFloor(),
            peerResident: false,
            peerIsIdle: true,
            hasTrustedPlan: true,
            hasRuntimeVerification: true,
            observedNonZeroLedgerOnOS: false,
            allowOnDemandComputePlan: false,
            enforceOnHardware: true
        ) == .inconclusive(.taskInfoUnavailable))

        // When task_info fails, limit == 0 + available (90 MiB < 131 MiB), yet available >= 58 MiB / 44 MiB / 32 MiB passes.
        #expect(CohereNanoModelStore.allowsKeyboardModelLoad(snapshot: failedPre) == true)
        #expect(LocalCleanupModelStore.allowsKeyboardModelLoad(snapshot: failedPre) == true)
        #expect(LocalCleanupModelStore.allowsKeyboardCleanup(snapshot: failedPre) == true)

        // v4.2 1024-ctx cleanup headroom floor is 32 MiB: 28 MiB fails while 36 MiB passes.
        let belowV42Floor = CohereNanoModelStore.KeyboardMemorySnapshot(
            footprint: 0,
            available: 28 << 20,
            neural: 0,
            hasTaskVMInfo: false
        )
        let aboveV42Floor = CohereNanoModelStore.KeyboardMemorySnapshot(
            footprint: 0,
            available: 36 << 20,
            neural: 0,
            hasTaskVMInfo: false
        )
        #expect(LocalCleanupModelStore.allowsKeyboardCleanup(snapshot: belowV42Floor) == false)
        #expect(LocalCleanupModelStore.allowsKeyboardCleanup(snapshot: aboveV42Floor) == true)

        // On real iOS hardware (`allowUnconstrainedZeroTelemetry: false`), an all-zero failed `task_info`
        // reading MUST NOT bypass Jetsam memory gates.
        let allZeroFailed = CohereNanoModelStore.KeyboardMemorySnapshot(
            footprint: 0,
            available: 0,
            neural: 0,
            hasTaskVMInfo: false
        )
        #expect(CohereNanoModelStore.allowsKeyboardModelLoad(snapshot: allZeroFailed, allowUnconstrainedZeroTelemetry: false) == false)
        #expect(CohereNanoModelStore.allowsParallelKeyboardWarmup(snapshot: allZeroFailed, allowUnconstrainedZeroTelemetry: false) == false)
        #expect(CohereNanoModelStore.allowsKeyboardChunkedTranscription(audioSeconds: 5, snapshot: allZeroFailed, allowUnconstrainedZeroTelemetry: false) == false)
        #expect(LocalCleanupModelStore.allowsKeyboardModelLoad(snapshot: allZeroFailed, allowUnconstrainedZeroTelemetry: false) == false)
        #expect(LocalCleanupModelStore.allowsKeyboardCleanup(snapshot: allZeroFailed, allowUnconstrainedZeroTelemetry: false) == false)

        let tightFailed = CohereNanoModelStore.KeyboardMemorySnapshot(
            footprint: 0,
            available: 20 << 20,
            neural: 0,
            hasTaskVMInfo: false
        )
        #expect(CohereNanoModelStore.allowsKeyboardModelLoad(snapshot: tightFailed) == false)
        #expect(LocalCleanupModelStore.allowsKeyboardCleanup(snapshot: tightFailed) == false)
    }

    @Test("Plan verification tokens stay separate from runtime ledger tokens and migrate untainted companion keys")
    func separatePlanAndRuntimeTokensPlusDiagnostics() throws {
        let suite = "test.ane.tokens.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }

        let os = "Version 27.3 (Build 24C69)"
        let cohereToken = CohereNanoModelStore.aneVerificationToken(for: "sha-cohere", osVersion: os)
        let cleanupToken = LocalCleanupModelStore.aneVerificationToken(for: "sha-cleanup", osVersion: os)

        // Legacy potentially-tainted keys alone must NOT count as MLComputePlan-verified.
        defaults.set(cohereToken, forKey: "cleardictation.cohereNano.aneVerifiedSHA")
        defaults.set(cleanupToken, forKey: "cleardictation.localCleanup.aneVerifiedToken")
        #expect(CohereNanoModelStore.isANEPlanVerified(for: "sha-cohere", osVersion: os, defaults: defaults) == false)
        #expect(LocalCleanupModelStore.isANEPlanVerified(for: "sha-cleanup", osVersion: os, defaults: defaults) == false)

        // Untainted legacy companion keys DO read through as MLComputePlan-verified on upgrade.
        defaults.set(cohereToken, forKey: "cleardictation.cohereNano.aneWarmedSHA")
        defaults.set(cleanupToken, forKey: "cleardictation.localCleanup.aneWarmedToken")
        #expect(CohereNanoModelStore.isANEPlanVerified(for: "sha-cohere", osVersion: os, defaults: defaults) == true)
        #expect(LocalCleanupModelStore.isANEPlanVerified(for: "sha-cleanup", osVersion: os, defaults: defaults) == true)

        // Clearing removes plan, legacy, and runtime tokens.
        CohereNanoModelStore.clearANEPlanVerification(defaults: defaults)
        LocalCleanupModelStore.clearANEPlanVerification(defaults: defaults)
        #expect(CohereNanoModelStore.isANEPlanVerified(for: "sha-cohere", osVersion: os, defaults: defaults) == false)
        #expect(LocalCleanupModelStore.isANEPlanVerified(for: "sha-cleanup", osVersion: os, defaults: defaults) == false)

        // Runtime ledger verification does NOT taint plan verification.
        CohereNanoModelStore.markANERuntimeVerified(for: "sha-cohere", osVersion: os, defaults: defaults)
        LocalCleanupModelStore.markANERuntimeVerified(for: "sha-cleanup", osVersion: os, defaults: defaults)
        #expect(CohereNanoModelStore.isANERuntimeVerified(for: "sha-cohere", osVersion: os, defaults: defaults) == true)
        #expect(CohereNanoModelStore.isANEPlanVerified(for: "sha-cohere", osVersion: os, defaults: defaults) == false)
        #expect(LocalCleanupModelStore.isANERuntimeVerified(for: "sha-cleanup", osVersion: os, defaults: defaults) == true)
        #expect(LocalCleanupModelStore.isANEPlanVerified(for: "sha-cleanup", osVersion: os, defaults: defaults) == false)

        // Failure diagnostics persist across subsequent Ready updates and routine resets, clearing only on explicit reset().
        let guardStore = CohereNanoLoadGuard(suiteName: suite, keyPrefix: "test.guard", build: "22")
        guardStore.recordFailureDiagnostic("ANE inconclusive (pre=2261 MB, post=426 MB, delta=-1835 MB)")
        guardStore.recordDiagnostic("Ready (90 MB used, 86 MB free, 426 MB ANE)")
        #expect(guardStore.lastDiagnostic == "Ready (90 MB used, 86 MB free, 426 MB ANE)")
        #expect(guardStore.lastFailureDiagnostic?.contains("delta=-1835 MB") == true)

        guardStore.reset(clearFailureDiagnostic: false)
        #expect(guardStore.lastDiagnostic == nil)
        #expect(guardStore.lastFailureDiagnostic?.contains("delta=-1835 MB") == true)

        guardStore.reset()
        #expect(guardStore.lastFailureDiagnostic == nil)
    }

    @Test("OnDeviceModelCoordinator serializes loads FIFO, handles cancelled waiters, evicts only idle peers, and tracks owner epochs")
    func coordinatorSerializationEvictionAndEpochs() async throws {
        let coordinator = OnDeviceModelCoordinator()
        let suite = "test.ane.coord.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }

        // 1. Monotonic non-zero ledger tracking ignores failed task_info and persists per OS.
        #expect(coordinator.hasObservedNonZeroNeuralLedger(osVersion: "27.3", defaults: defaults) == false)
        coordinator.recordNeuralLedgerObservation(426 << 20, hasTaskVMInfo: false, osVersion: "27.3", defaults: defaults)
        #expect(coordinator.hasObservedNonZeroNeuralLedger(osVersion: "27.3", defaults: defaults) == false)
        coordinator.recordNeuralLedgerObservation(426 << 20, hasTaskVMInfo: true, osVersion: "27.3", defaults: defaults)
        #expect(coordinator.hasObservedNonZeroNeuralLedger(osVersion: "27.3", defaults: defaults) == true)
        let freshCoordinator = OnDeviceModelCoordinator()
        #expect(freshCoordinator.hasObservedNonZeroNeuralLedger(osVersion: "27.3", defaults: defaults) == true)
        #expect(freshCoordinator.hasObservedNonZeroNeuralLedger(osVersion: "27.4", defaults: defaults) == false)

        // 2. Peer residency & busy-inference gating.
        final class Box: @unchecked Sendable {
            var evictions = 0
            var order: [Int] = []
        }
        let box = Box()
        coordinator.registerEvictor(for: .localCleanup) {
            box.evictions += 1
            coordinator.setResident(false, for: .localCleanup)
            return true
        }
        coordinator.setResident(true, for: .localCleanup)
        coordinator.beginInference(for: .localCleanup)
        #expect(coordinator.peerStatus(excluding: .cohereKeyboard) == .init(resident: true, allIdle: false))
        #expect(await coordinator.evictIdlePeers(excluding: .cohereKeyboard) == false)
        #expect(box.evictions == 0)

        coordinator.endInference(for: .localCleanup)
        #expect(coordinator.peerStatus(excluding: .cohereKeyboard) == .init(resident: true, allIdle: true))
        #expect(await coordinator.evictIdlePeers(excluding: .cohereKeyboard) == true)
        #expect(box.evictions == 1)
        #expect(coordinator.isResident(.localCleanup) == false)

        // 3. FIFO load serialization + cancelled queued waiter does not wedge subsequent loads.
        let gate = AsyncStream<Void>.makeStream()
        let firstEntered = AsyncStream<Void>.makeStream()
        let firstTask = Task {
            try await coordinator.withSerializedLoad {
                #expect(coordinator.isLoadInFlight == true)
                box.order.append(1)
                firstEntered.continuation.yield()
                for await _ in gate.stream { break }
            }
        }
        for await _ in firstEntered.stream { break }

        let cancelledTask = Task {
            try await coordinator.withSerializedLoad {
                box.order.append(2)
            }
        }
        let thirdTask = Task {
            try await coordinator.withSerializedLoad {
                box.order.append(3)
            }
        }
        try? await Task.sleep(for: .milliseconds(30))
        cancelledTask.cancel()
        gate.continuation.yield()
        gate.continuation.finish()

        try await firstTask.value
        do {
            try await cancelledTask.value
            Issue.record("Expected cancelled queued waiter to throw CancellationError")
        } catch is CancellationError {
            // Expected.
        }
        try await thirdTask.value
        #expect(box.order == [1, 3])
        #expect(coordinator.isLoadInFlight == false)

        // 4. Owner epoch tracking stays strictly monotonic across A -> B -> A -> C reactivations (never colliding with B).
        let epochA = coordinator.claimNextOwnerEpoch()
        #expect(coordinator.isCurrentOwnerEpoch(epochA) == true)
        let epochB = coordinator.claimNextOwnerEpoch()
        #expect(epochB > epochA)
        #expect(coordinator.isCurrentOwnerEpoch(epochA) == false)
        #expect(coordinator.isCurrentOwnerEpoch(epochB) == true)

        // A reappears and reactivates epochA; a subsequent C must get a brand-new token != epochB.
        coordinator.activateOwnerEpoch(epochA)
        #expect(coordinator.isCurrentOwnerEpoch(epochA) == true)
        #expect(coordinator.isCurrentOwnerEpoch(epochB) == false)
        let epochC = coordinator.claimNextOwnerEpoch()
        #expect(epochC > epochB)
        #expect(epochC != epochB)
        #expect(coordinator.isCurrentOwnerEpoch(epochB) == false)
        #expect(coordinator.isCurrentOwnerEpoch(epochC) == true)
    }

    @Test("Residual draining peer ledger after eviction blocks CPU fallback while still accepting positive delta and drained retry")
    func residualPeerLedgerAfterEvictionAndDrainResample() async {
        let minDelta = CohereNanoModelStore.minimumNeuralEngineLedgerDelta
        let isolatedFloor = CohereNanoModelStore.minimumIsolatedNeuralBytes

        // 1. Astra counterexample: Clear Local (`2381 MiB` v4.2 ANE) was evicted, `peerResident` is now false,
        //    but `aned` hasn't drained the 2381 MiB yet. A CPU-fallback Cohere load sees 2381 -> 2381 MiB.
        //    With `peerRecentlyEvicted: true`, it MUST return `.inconclusive(.ambiguousLedger)` instead of `.isolatedFloor`!
        #expect(NeuralEnginePlacementVerifier.evaluate(
            model: .cohereNano,
            before: Self.snapshot(neuralMiB: 2381),
            after: Self.snapshot(neuralMiB: 2381),
            minDelta: minDelta,
            isolatedFloor: isolatedFloor,
            coResidentFloor: nil,
            peerResident: false,
            peerIsIdle: true,
            peerRecentlyEvicted: true,
            hasTrustedPlan: true,
            hasRuntimeVerification: true,
            observedNonZeroLedgerOnOS: true,
            allowOnDemandComputePlan: false,
            enforceOnHardware: true
        ) == .inconclusive(.ambiguousLedger))

        // 2. If Cohere genuinely lands on ANE while Clear Local is still draining (`2381 -> 2807 MiB`),
        //    the positive delta (`+426 MiB >= 20 MiB`) STILL accepts immediately via `.ledgerDelta`!
        #expect(NeuralEnginePlacementVerifier.evaluate(
            model: .cohereNano,
            before: Self.snapshot(neuralMiB: 2381),
            after: Self.snapshot(neuralMiB: 2807),
            minDelta: minDelta,
            isolatedFloor: isolatedFloor,
            coResidentFloor: nil,
            peerResident: false,
            peerIsIdle: true,
            peerRecentlyEvicted: true,
            hasTrustedPlan: true,
            hasRuntimeVerification: true,
            observedNonZeroLedgerOnOS: true,
            allowOnDemandComputePlan: false,
            enforceOnHardware: true
        ) == .accepted(.ledgerDelta))

        // 3. Once Clear Local drains (`0 -> 426 MiB`), Attempt 2 accepts via `.ledgerDelta`.
        #expect(NeuralEnginePlacementVerifier.evaluate(
            model: .cohereNano,
            before: Self.snapshot(neuralMiB: 0),
            after: Self.snapshot(neuralMiB: 426),
            minDelta: minDelta,
            isolatedFloor: isolatedFloor,
            coResidentFloor: nil,
            peerResident: false,
            peerIsIdle: true,
            peerRecentlyEvicted: true,
            hasTrustedPlan: true,
            hasRuntimeVerification: true,
            observedNonZeroLedgerOnOS: true,
            allowOnDemandComputePlan: false,
            enforceOnHardware: true
        ) == .accepted(.ledgerDelta))

        // 4. v4.2 Clear Local co-resident surface reuse (`2381 -> 2381 MiB`) and isolated reuse (`1955 -> 1955 MiB`).
        let v42Floor = LocalCleanupModelStore.isolatedNeuralFloor(modelBytes: 1_300_000_000)
        let v42CoFloor = LocalCleanupModelStore.coResidentNeuralFloor(isolatedFloor: v42Floor)
        #expect(v42Floor == 600 << 20)
        #expect(v42CoFloor == 1050 << 20)
        #expect(NeuralEnginePlacementVerifier.evaluate(
            model: .localCleanup,
            before: Self.snapshot(neuralMiB: 2381),
            after: Self.snapshot(neuralMiB: 2381),
            minDelta: LocalCleanupModelStore.minimumNeuralEngineLedgerDelta,
            isolatedFloor: v42Floor,
            coResidentFloor: v42CoFloor,
            peerResident: true,
            peerIsIdle: true,
            peerRecentlyEvicted: false,
            hasTrustedPlan: true,
            hasRuntimeVerification: true,
            observedNonZeroLedgerOnOS: true,
            allowOnDemandComputePlan: false,
            enforceOnHardware: true
        ) == .accepted(.coResidentFloor))

        // 5. Bounded drain helper waits past partial multi-chunk drains (2381 -> 1372 -> 0) and
        //    exits immediately once neural drops below `targetFloor`.
        final class SampleBox: @unchecked Sendable {
            var calls = 0
            let sequence: [UInt64]
            init(_ seq: [UInt64]) { self.sequence = seq }
            func next() -> CohereNanoModelStore.KeyboardMemorySnapshot {
                let idx = min(calls, sequence.count - 1)
                calls += 1
                return OnDeviceANEVerificationTests.snapshot(neuralMiB: sequence[idx])
            }
        }
        let draining = SampleBox([2381, 1372, 0, 0])
        await OnDeviceModelCoordinator.waitForNeuralDrain(
            targetFloor: 200 << 20,
            neuralBeforeEvict: 2381 << 20,
            minDrop: 20 << 20,
            maxAttempts: 10,
            interval: .milliseconds(1),
            sample: { draining.next() }
        )
        #expect(draining.calls == 3)

        let stagnant = SampleBox([2381, 1372, 1372, 1372])
        await OnDeviceModelCoordinator.waitForNeuralDrain(
            targetFloor: 200 << 20,
            neuralBeforeEvict: 2381 << 20,
            minDrop: 20 << 20,
            maxAttempts: 4,
            interval: .milliseconds(1),
            sample: { stagnant.next() }
        )
        #expect(stagnant.calls == 4)
    }

    @Test("Incomplete Cohere cost metadata returns inconclusive and negative unsupported markers stay scoped and recoverable")
    func incompleteCostMetadataAndUnsupportedPersistence() throws {
        // 1. Missing op costs for >= 25% of executable ops prevents affirmative `.unsupported` lockout.
        let incompleteCost = NeuralEngineComputePlanInspector.evaluateCohereEncoderMetrics(
            neuralWeight: 20,
            missingUsageWeight: 0,
            totalWeight: 100,
            executableOps: 100,
            missingCostOps: 30
        )
        if case .inconclusive(let msg) = incompleteCost {
            #expect(msg.contains("incomplete cost metadata"))
        } else {
            Issue.record("Expected inconclusive for incomplete cost metadata, got \(incompleteCost)")
        }

        // 2. Complete cost metadata with < 50% ANE returns affirmative `.unsupported`.
        let genuinelyUnsupported = NeuralEngineComputePlanInspector.evaluateCohereEncoderMetrics(
            neuralWeight: 20,
            missingUsageWeight: 0,
            totalWeight: 100,
            executableOps: 100,
            missingCostOps: 0
        )
        if case .unsupported = genuinelyUnsupported {
            // Expected.
        } else {
            Issue.record("Expected unsupported for complete low-ANE metrics, got \(genuinelyUnsupported)")
        }

        // 3. Scoped negative `.unsupported` markers isolate by artifact, OS, and policy version, and clear on recovery.
        let suite = "test.ane.unsupported.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }

        let os = "Version 27.3 (Build 24C69)"
        CohereNanoModelStore.markANEPlanVerified(for: "sha-c", osVersion: os, defaults: defaults)
        LocalCleanupModelStore.markANEPlanVerified(for: "sha-l", osVersion: os, defaults: defaults)

        CohereNanoModelStore.markANEPlanUnsupported(for: "sha-c", osVersion: os, defaults: defaults)
        LocalCleanupModelStore.markANEPlanUnsupported(for: "sha-l", osVersion: os, defaults: defaults)

        #expect(CohereNanoModelStore.isANEPlanVerified(for: "sha-c", osVersion: os, defaults: defaults) == false)
        #expect(CohereNanoModelStore.isANEPlanMarkedUnsupported(for: "sha-c", osVersion: os, defaults: defaults) == true)
        #expect(CohereNanoModelStore.isANEPlanMarkedUnsupported(for: "sha-c-new", osVersion: os, defaults: defaults) == false)
        #expect(CohereNanoModelStore.isANEPlanMarkedUnsupported(for: "sha-c", osVersion: "Version 27.4", defaults: defaults) == false)
        #expect(CohereNanoModelStore.isANEPlanMarkedUnsupported(for: "sha-c", osVersion: os, policyVersion: "v2", defaults: defaults) == false)

        #expect(LocalCleanupModelStore.isANEPlanVerified(for: "sha-l", osVersion: os, defaults: defaults) == false)
        #expect(LocalCleanupModelStore.isANEPlanMarkedUnsupported(for: "sha-l", osVersion: os, defaults: defaults) == true)
        #expect(LocalCleanupModelStore.isANEPlanMarkedUnsupported(for: "sha-l-new", osVersion: os, defaults: defaults) == false)
        #expect(LocalCleanupModelStore.isANEPlanMarkedUnsupported(for: "sha-l", osVersion: "Version 27.4", defaults: defaults) == false)
        #expect(LocalCleanupModelStore.isANEPlanMarkedUnsupported(for: "sha-l", osVersion: os, policyVersion: "v2", defaults: defaults) == false)

        // Deliberate successful re-verification clears the negative marker immediately.
        CohereNanoModelStore.markANEPlanVerified(for: "sha-c", osVersion: os, defaults: defaults)
        LocalCleanupModelStore.markANEPlanVerified(for: "sha-l", osVersion: os, defaults: defaults)
        #expect(CohereNanoModelStore.isANEPlanMarkedUnsupported(for: "sha-c", osVersion: os, defaults: defaults) == false)
        #expect(LocalCleanupModelStore.isANEPlanMarkedUnsupported(for: "sha-l", osVersion: os, defaults: defaults) == false)
    }

    @Test("LocalCleanupRuntimeCache evictNow returns recoverable lowMemoryHeadroom without phantom residency, and waiter cancellation unwinds immediately")
    func runtimeCacheEvictionVsCancellationAndNoPhantomResidency() async throws {
        let coordinator = OnDeviceModelCoordinator()
        let cache = LocalCleanupRuntimeCache(coordinator: coordinator)

        // Create a minimal dummy Installed struct (never reaches MLModel because we hold the load lock).
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("cache-evict-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmp) }
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        let dummyFile = tmp.appendingPathComponent("dummy")
        try Data("x".utf8).write(to: dummyFile)
        let installed = LocalCleanupModelStore.Installed(
            directory: tmp,
            model: tmp,
            embedTokens: dummyFile,
            embedDType: .int8,
            embedScales: dummyFile,
            ropeCosFull: dummyFile,
            ropeSinFull: dummyFile,
            ropeCosSliding: nil,
            ropeSinSliding: nil,
            tokenizer: dummyFile,
            tokenizerCache: nil,
            metadata: dummyFile,
            licenses: nil,
            marker: "test-marker-\(UUID().uuidString)"
        )

        // Hold the serialized load lock so `clean()` queues inside `inFlightLoad`.
        let entered = AsyncStream<Void>.makeStream()
        let releaseGate = AsyncStream<Void>.makeStream()
        let lockHolder = Task {
            try await coordinator.withSerializedLoad {
                entered.continuation.yield()
                for await _ in releaseGate.stream { break }
            }
        }
        for await _ in entered.stream { break }

        // 1. Live `clean()` waiter interrupted by `evictNow()` (e.g. memory warning) MUST receive
        //    recoverable `.lowMemoryHeadroom` (never `CancellationError`) and leave residency false.
        let cleanTask = Task {
            try await cache.clean(
                rawTranscript: "hello world",
                config: .default,
                installed: installed
            )
        }
        try? await Task.sleep(for: .milliseconds(30))
        await cache.evictNow()

        do {
            _ = try await cleanTask.value
            Issue.record("Expected clean() to fail with lowMemoryHeadroom after evictNow()")
        } catch let err as LocalCleanupRuntimeError {
            #expect(err == .lowMemoryHeadroom)
        } catch {
            Issue.record("Expected LocalCleanupRuntimeError.lowMemoryHeadroom, got \(error)")
        }
        #expect(coordinator.isResident(.localCleanup) == false)

        // 2. Cancelling a single waiter while another load holds the gate MUST unwind immediately
        //    with CancellationError and leave residency false.
        let prewarmTask = Task {
            try await cache.prewarm(installed: installed)
        }
        try? await Task.sleep(for: .milliseconds(30))
        prewarmTask.cancel()
        do {
            _ = try await prewarmTask.value
            Issue.record("Expected cancelled prewarm() to throw CancellationError")
        } catch is CancellationError {
            // Expected.
        } catch {
            Issue.record("Expected CancellationError, got \(error)")
        }
        #expect(coordinator.isResident(.localCleanup) == false)

        releaseGate.continuation.yield()
        releaseGate.continuation.finish()
        try await lockHolder.value
        #expect(coordinator.isLoadInFlight == false)
        #expect(coordinator.isResident(.localCleanup) == false)
    }

    @Test("Warm Clear Local co-residency threshold avoids ping-pong eviction at 56-71 MiB while cold compiles and tight headroom still reclaim peers")
    func warmCoResidencyPolicyAndAdaptiveTeardownGrace() async throws {
        let mb: UInt64 = 1 << 20
        let tight = Self.snapshot(footprintMiB: 100, availableMiB: 50, neuralMiB: 426)
        let midCoResident = Self.snapshot(footprintMiB: 90, availableMiB: 64, neuralMiB: 426)
        let ample = Self.snapshot(footprintMiB: 80, availableMiB: 84, neuralMiB: 426)
        let lowLimit = Self.snapshot(footprintMiB: 60, availableMiB: 60, neuralMiB: 0)

        // 1. Warm co-residency gate requires >= 56 MiB free AND >= 131 MiB limit.
        #expect(LocalCleanupModelStore.allowsKeyboardWarmCoResidentLoad(snapshot: tight, allowUnconstrainedZeroTelemetry: false) == false)
        #expect(LocalCleanupModelStore.allowsKeyboardWarmCoResidentLoad(snapshot: midCoResident, allowUnconstrainedZeroTelemetry: false) == true)
        #expect(LocalCleanupModelStore.allowsKeyboardWarmCoResidentLoad(snapshot: ample, allowUnconstrainedZeroTelemetry: false) == true)
        #expect(LocalCleanupModelStore.allowsKeyboardWarmCoResidentLoad(snapshot: lowLimit, allowUnconstrainedZeroTelemetry: false) == false)

        // 2. Peer eviction policy: cold compiles ALWAYS evict; warm loads only evict below 56 MiB.
        #expect(LocalCleanupModelStore.shouldEvictPeerBeforeLoad(isColdCompile: true, snapshot: ample, allowUnconstrainedZeroTelemetry: false) == true)
        #expect(LocalCleanupModelStore.shouldEvictPeerBeforeLoad(isColdCompile: true, snapshot: midCoResident, allowUnconstrainedZeroTelemetry: false) == true)
        #expect(LocalCleanupModelStore.shouldEvictPeerBeforeLoad(isColdCompile: false, snapshot: ample, allowUnconstrainedZeroTelemetry: false) == false)
        #expect(LocalCleanupModelStore.shouldEvictPeerBeforeLoad(isColdCompile: false, snapshot: midCoResident, allowUnconstrainedZeroTelemetry: false) == false)
        #expect(LocalCleanupModelStore.shouldEvictPeerBeforeLoad(isColdCompile: false, snapshot: tight, allowUnconstrainedZeroTelemetry: false) == true)

        // 3. Adaptive teardown eviction grace window: 15s when headroom >= 72 MiB, 2.5s when tight.
        #expect(DictationPipeline.recommendedTeardownEvictionGraceDelay(snapshot: ample, allowUnconstrainedZeroTelemetry: false) == DictationPipeline.healthyTeardownEvictionGraceDelay)
        #expect(DictationPipeline.recommendedTeardownEvictionGraceDelay(snapshot: midCoResident, allowUnconstrainedZeroTelemetry: false) == DictationPipeline.tightTeardownEvictionGraceDelay)
        #expect(DictationPipeline.recommendedTeardownEvictionGraceDelay(snapshot: tight, allowUnconstrainedZeroTelemetry: false) == DictationPipeline.tightTeardownEvictionGraceDelay)
        #expect(LocalCleanupRuntimeCache.defaultIdleTTL == .seconds(300))

        // 4. prewarmWarmIfCoResident never runs a cold compile when the model is not yet warmed on disk.
        let coordinator = OnDeviceModelCoordinator()
        let cache = LocalCleanupRuntimeCache(coordinator: coordinator)
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("warm-prewarm-cold-skip-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmp) }
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        let dummyFile = tmp.appendingPathComponent("dummy")
        try Data("x".utf8).write(to: dummyFile)
        let unwarmed = LocalCleanupModelStore.Installed(
            directory: tmp,
            model: tmp,
            embedTokens: dummyFile,
            embedDType: .int8,
            embedScales: dummyFile,
            ropeCosFull: dummyFile,
            ropeSinFull: dummyFile,
            ropeCosSliding: nil,
            ropeSinSliding: nil,
            tokenizer: dummyFile,
            tokenizerCache: nil,
            metadata: dummyFile,
            licenses: nil,
            marker: "unwarmed-\(UUID().uuidString)"
        )
        let didPrewarm = await cache.prewarmWarmIfCoResident(installed: unwarmed)
        #expect(didPrewarm == false)
        #expect(coordinator.isResident(.localCleanup) == false)
        _ = mb
    }

    @Test("LocalCleanupRuntimeCache handleMemoryWarning preserves active cold E5RT prewarm while evicting warm prewarms and live clean requests")
    func runtimeCacheMemoryWarningPreservesColdPrewarmOnly() async throws {
        // 1. Post-warning retention and warmup-marker gates.
        let recovered = Self.snapshot(footprintMiB: 90, availableMiB: 64, neuralMiB: 1835)
        let boundary = Self.snapshot(footprintMiB: 100, availableMiB: 56, neuralMiB: 1835)
        let tight = Self.snapshot(footprintMiB: 115, availableMiB: 48, neuralMiB: 1835)
        let lowLimit = Self.snapshot(footprintMiB: 50, availableMiB: 60, neuralMiB: 0)

        #expect(LocalCleanupModelStore.canRetainRuntimeAfterMemoryWarning(snapshot: recovered, allowUnconstrainedZeroTelemetry: false) == true)
        #expect(LocalCleanupModelStore.canRetainRuntimeAfterMemoryWarning(snapshot: boundary, allowUnconstrainedZeroTelemetry: false) == true)
        #expect(LocalCleanupModelStore.canRetainRuntimeAfterMemoryWarning(snapshot: tight, allowUnconstrainedZeroTelemetry: false) == false)
        #expect(LocalCleanupModelStore.canRetainRuntimeAfterMemoryWarning(snapshot: lowLimit, allowUnconstrainedZeroTelemetry: false) == false)

        #expect(LocalCleanupRuntimeCache.shouldRetainColdPrewarmResult(
            receivedMemoryWarning: false,
            hasLiveCleanupRequest: false,
            postLoadSnapshot: tight,
            allowUnconstrainedZeroTelemetry: false
        ) == true)
        #expect(LocalCleanupRuntimeCache.shouldRetainColdPrewarmResult(
            receivedMemoryWarning: true,
            hasLiveCleanupRequest: false,
            postLoadSnapshot: recovered,
            allowUnconstrainedZeroTelemetry: false
        ) == true)
        #expect(LocalCleanupRuntimeCache.shouldRetainColdPrewarmResult(
            receivedMemoryWarning: true,
            hasLiveCleanupRequest: false,
            postLoadSnapshot: tight,
            allowUnconstrainedZeroTelemetry: false
        ) == false)
        #expect(LocalCleanupRuntimeCache.shouldRetainColdPrewarmResult(
            receivedMemoryWarning: true,
            hasLiveCleanupRequest: true,
            postLoadSnapshot: tight,
            allowUnconstrainedZeroTelemetry: false
        ) == true)

        #expect(LocalCleanupRuntimeCache.shouldMarkRuntimeWarmed(declaredPrefillChunkLen: 0, supportsChunkedPrefill: false) == true)
        #expect(LocalCleanupRuntimeCache.shouldMarkRuntimeWarmed(declaredPrefillChunkLen: 64, supportsChunkedPrefill: true) == true)
        #expect(LocalCleanupRuntimeCache.shouldMarkRuntimeWarmed(declaredPrefillChunkLen: 64, supportsChunkedPrefill: false) == false)

        // Create a dummy Installed bundle; serialized load lock prevents MLModel invocation.
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("cache-memwarn-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmp) }
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        let dummyFile = tmp.appendingPathComponent("dummy")
        try Data("x".utf8).write(to: dummyFile)
        let installed = LocalCleanupModelStore.Installed(
            directory: tmp,
            model: tmp,
            embedTokens: dummyFile,
            embedDType: .int8,
            embedScales: dummyFile,
            ropeCosFull: dummyFile,
            ropeSinFull: dummyFile,
            ropeCosSliding: nil,
            ropeSinSliding: nil,
            tokenizer: dummyFile,
            tokenizerCache: nil,
            metadata: dummyFile,
            licenses: nil,
            marker: "memwarn-marker-\(UUID().uuidString)"
        )

        // 2. Cold prewarm (Twin Dials Stage 2) MUST survive handleMemoryWarning() instead of
        //    failing immediately with `.lowMemoryHeadroom`, while recording the warning flag.
        do {
            let coordinator = OnDeviceModelCoordinator()
            let cache = LocalCleanupRuntimeCache(
                coordinator: coordinator,
                isRuntimeWarmed: { _ in false }
            )
            let entered = AsyncStream<Void>.makeStream()
            let releaseGate = AsyncStream<Void>.makeStream()
            let lockHolder = Task {
                try await coordinator.withSerializedLoad {
                    entered.continuation.yield()
                    for await _ in releaseGate.stream { break }
                }
            }
            for await _ in entered.stream { break }

            let coldPrewarm = Task {
                try await cache.prewarm(installed: installed)
            }
            let waitDeadline = ContinuousClock.now + .seconds(2)
            while await !cache.hasInFlightLoadForTesting && ContinuousClock.now < waitDeadline {
                try? await Task.sleep(for: .milliseconds(5))
            }
            #expect(await cache.hasInFlightLoadForTesting == true)

            await cache.handleMemoryWarning()
            #expect(await cache.hasInFlightLoadForTesting == true)
            #expect(await cache.hasInFlightMemoryWarningForTesting == true)

            // Unconditional evictNow() (e.g. model removal) still fails the waiter immediately.
            await cache.evictNow()
            do {
                try await coldPrewarm.value
                Issue.record("Expected evictNow() to terminate cold prewarm")
            } catch let err as LocalCleanupRuntimeError {
                #expect(err == .lowMemoryHeadroom)
            }

            releaseGate.continuation.yield()
            releaseGate.continuation.finish()
            try await lockHolder.value
        }

        // 3. Warm prewarm (already compiled on disk) MUST still abort on handleMemoryWarning().
        do {
            let coordinator = OnDeviceModelCoordinator()
            let cache = LocalCleanupRuntimeCache(
                coordinator: coordinator,
                isRuntimeWarmed: { _ in true }
            )
            let entered = AsyncStream<Void>.makeStream()
            let releaseGate = AsyncStream<Void>.makeStream()
            let lockHolder = Task {
                try await coordinator.withSerializedLoad {
                    entered.continuation.yield()
                    for await _ in releaseGate.stream { break }
                }
            }
            for await _ in entered.stream { break }

            let warmPrewarm = Task {
                try await cache.prewarm(installed: installed)
            }
            let waitDeadline = ContinuousClock.now + .seconds(2)
            while await !cache.hasInFlightLoadForTesting && ContinuousClock.now < waitDeadline {
                try? await Task.sleep(for: .milliseconds(5))
            }
            #expect(await cache.hasInFlightLoadForTesting == true)

            await cache.handleMemoryWarning()
            #expect(await cache.hasInFlightLoadForTesting == false)
            do {
                try await warmPrewarm.value
                Issue.record("Expected handleMemoryWarning() to evict warm prewarm")
            } catch let err as LocalCleanupRuntimeError {
                #expect(err == .lowMemoryHeadroom)
            }

            releaseGate.continuation.yield()
            releaseGate.continuation.finish()
            try await lockHolder.value
        }

        // 4. Live clean() request (even on an unwarmed model) MUST still fail fast with
        //    `.lowMemoryHeadroom` on handleMemoryWarning() so dictation falls back to raw transcript.
        do {
            let coordinator = OnDeviceModelCoordinator()
            let cache = LocalCleanupRuntimeCache(
                coordinator: coordinator,
                isRuntimeWarmed: { _ in false }
            )
            let entered = AsyncStream<Void>.makeStream()
            let releaseGate = AsyncStream<Void>.makeStream()
            let lockHolder = Task {
                try await coordinator.withSerializedLoad {
                    entered.continuation.yield()
                    for await _ in releaseGate.stream { break }
                }
            }
            for await _ in entered.stream { break }

            let cleanTask = Task {
                try await cache.clean(
                    rawTranscript: "hello world",
                    config: .default,
                    installed: installed
                )
            }
            let waitDeadline = ContinuousClock.now + .seconds(2)
            while await !cache.hasInFlightLoadForTesting && ContinuousClock.now < waitDeadline {
                try? await Task.sleep(for: .milliseconds(5))
            }
            #expect(await cache.hasInFlightLoadForTesting == true)

            await cache.handleMemoryWarning()
            #expect(await cache.hasInFlightLoadForTesting == false)
            do {
                _ = try await cleanTask.value
                Issue.record("Expected handleMemoryWarning() to fail live clean() with lowMemoryHeadroom")
            } catch let err as LocalCleanupRuntimeError {
                #expect(err == .lowMemoryHeadroom)
            }
            #expect(coordinator.isResident(.localCleanup) == false)

            releaseGate.continuation.yield()
            releaseGate.continuation.finish()
            try await lockHolder.value
        }

        // 5. Cold prewarm upgraded by a joining live clean() MUST evict cleanly on handleMemoryWarning().
        do {
            let coordinator = OnDeviceModelCoordinator()
            let cache = LocalCleanupRuntimeCache(
                coordinator: coordinator,
                isRuntimeWarmed: { _ in false }
            )
            let entered = AsyncStream<Void>.makeStream()
            let releaseGate = AsyncStream<Void>.makeStream()
            let lockHolder = Task {
                try await coordinator.withSerializedLoad {
                    entered.continuation.yield()
                    for await _ in releaseGate.stream { break }
                }
            }
            for await _ in entered.stream { break }

            let coldPrewarm = Task {
                try await cache.prewarm(installed: installed)
            }
            let waitDeadline = ContinuousClock.now + .seconds(2)
            while await !cache.hasInFlightLoadForTesting && ContinuousClock.now < waitDeadline {
                try? await Task.sleep(for: .milliseconds(5))
            }
            let joiningClean = Task {
                try await cache.clean(
                    rawTranscript: "hello world",
                    config: .default,
                    installed: installed
                )
            }
            try? await Task.sleep(for: .milliseconds(25))

            await cache.handleMemoryWarning()
            #expect(await cache.hasInFlightLoadForTesting == false)
            do {
                try await coldPrewarm.value
                Issue.record("Expected joined cold prewarm to fail with lowMemoryHeadroom")
            } catch let err as LocalCleanupRuntimeError {
                #expect(err == .lowMemoryHeadroom)
            }
            do {
                _ = try await joiningClean.value
                Issue.record("Expected joining live clean() to fail with lowMemoryHeadroom")
            } catch let err as LocalCleanupRuntimeError {
                #expect(err == .lowMemoryHeadroom)
            }

            releaseGate.continuation.yield()
            releaseGate.continuation.finish()
            try await lockHolder.value
        }
    }

    @Test("verifyLocalCleanupModel retries transient ANECompilerService load failures per function without rerunning decode")
    func verifyLocalCleanupRetriesTransientLoadFailures() async {
        actor ProbeRecorder {
            var calls: [String] = []
            var responsesByFunction: [String: [NeuralEngineComputePlanInspector.SingleProbeOutcome]]

            init(_ responses: [String: [NeuralEngineComputePlanInspector.SingleProbeOutcome]]) {
                self.responsesByFunction = responses
            }

            func next(for fn: String?) -> NeuralEngineComputePlanInspector.SingleProbeOutcome {
                let key = fn ?? "nil"
                calls.append(key)
                guard var list = responsesByFunction[key], !list.isEmpty else {
                    return .inspected(result: .supported, functionNames: ["decode", "prefill"])
                }
                let head = list.removeFirst()
                responsesByFunction[key] = list
                return head
            }
        }

        // 1. Real iPhone Duo incident: `decode` hits transient XPC 4097 (`ANECompilerService` idle
        //    Jetsam kill right after Cohere verify), retries and passes, then `prefill` passes once.
        let decodeRecovery = ProbeRecorder([
            "decode": [
                .loadFailed("Could not create connection [NSCocoaErrorDomain:4097]"),
                .inspected(result: .supported, functionNames: ["decode", "prefill"]),
            ],
            "prefill": [
                .inspected(result: .supported, functionNames: ["decode", "prefill"]),
            ],
        ])
        let result1 = await NeuralEngineComputePlanInspector.verifyLocalCleanupWithProbe(
            expectsPrefill: true,
            retryDelays: [.zero, .zero]
        ) { fn in
            await decodeRecovery.next(for: fn)
        }
        #expect(result1 == .supported)
        #expect(await decodeRecovery.calls == ["decode", "decode", "prefill"])

        // 2. `decode` succeeds once, `prefill` fails twice transiently then passes on attempt 3
        //    without re-running `decode`.
        let prefillRecovery = ProbeRecorder([
            "decode": [
                .inspected(result: .supported, functionNames: ["decode", "prefill"]),
            ],
            "prefill": [
                .loadFailed("E5RT transient 1"),
                .loadFailed("E5RT transient 2"),
                .inspected(result: .supported, functionNames: ["decode", "prefill"]),
            ],
        ])
        let result2 = await NeuralEngineComputePlanInspector.verifyLocalCleanupWithProbe(
            expectsPrefill: true,
            retryDelays: [.zero, .zero]
        ) { fn in
            await prefillRecovery.next(for: fn)
        }
        #expect(result2 == .supported)
        #expect(await prefillRecovery.calls == ["decode", "prefill", "prefill", "prefill"])

        // 3. Exhausting all retries returns `.inconclusive` with the final error detail.
        let exhausted = ProbeRecorder([
            "decode": [
                .loadFailed("err1"),
                .loadFailed("err2"),
                .loadFailed("err3 [NSCocoaErrorDomain:4097]"),
            ],
        ])
        let result3 = await NeuralEngineComputePlanInspector.verifyLocalCleanupWithProbe(
            expectsPrefill: true,
            retryDelays: [.zero, .zero]
        ) { fn in
            await exhausted.next(for: fn)
        }
        #expect(result3 == .inconclusive("decode plan load failed: err3 [NSCocoaErrorDomain:4097]"))
        #expect(await exhausted.calls == ["decode", "decode", "decode"])

        // 4. Affirmative `.unsupported` never retries.
        let unsupported = ProbeRecorder([
            "decode": [
                .inspected(result: .unsupported("decode planned 4/1608 ops off Neural Engine"), functionNames: ["decode", "prefill"]),
            ],
        ])
        let result4 = await NeuralEngineComputePlanInspector.verifyLocalCleanupWithProbe(
            expectsPrefill: true,
            retryDelays: [.zero, .zero]
        ) { fn in
            await unsupported.next(for: fn)
        }
        #expect(result4 == .unsupported("decode planned 4/1608 ops off Neural Engine"))
        #expect(await unsupported.calls == ["decode"])

        // 5. Cancellation exits immediately during retry backoff without invoking further probes.
        let cancelRecorder = ProbeRecorder([
            "decode": [
                .loadFailed("transient"),
                .inspected(result: .supported, functionNames: ["decode", "prefill"]),
            ],
        ])
        let cancelTask = Task {
            await NeuralEngineComputePlanInspector.verifyLocalCleanupWithProbe(
                expectsPrefill: true,
                retryDelays: [.seconds(10)]
            ) { fn in
                await cancelRecorder.next(for: fn)
            }
        }
        try? await Task.sleep(for: .milliseconds(30))
        cancelTask.cancel()
        let result5 = await cancelTask.value
        #expect(result5 == .inconclusive("cancelled"))
        #expect(await cancelRecorder.calls == ["decode"])
    }

    @Test("formatLoadError preserves NSError domain, code, and underlying error details")
    func formatLoadErrorIncludesDomainAndUnderlying() {
        let inner = NSError(
            domain: NSCocoaErrorDomain,
            code: 4097,
            userInfo: [NSLocalizedDescriptionKey: "connection to service named com.apple.ANECompilerService was interrupted"]
        )
        let outer = NSError(
            domain: "com.apple.CoreML",
            code: 11,
            userInfo: [
                NSLocalizedDescriptionKey: "E5RT compilation failed",
                NSUnderlyingErrorKey: inner,
            ]
        )
        let formatted = NeuralEngineComputePlanInspector.formatLoadError(outer)
        #expect(formatted.contains("E5RT compilation failed"))
        #expect(formatted.contains("com.apple.CoreML:11"))
        #expect(formatted.contains("NSCocoaErrorDomain:4097"))
    }

    @Test("Clear Local accepts cold ANE ledger delta without prior companion plan, and triggers lazy MLComputePlan only on zero or unverified floor")
    func clearLocalLazyComputePlanFallbackWithoutCompanionVerification() {
        let minDelta = LocalCleanupModelStore.minimumNeuralEngineLedgerDelta
        let isolatedFloor = LocalCleanupModelStore.defaultIsolatedNeuralBytes
        let coResidentFloor = LocalCleanupModelStore.coResidentNeuralFloor(isolatedFloor: isolatedFloor)

        // 1. Fresh install with no companion-app MLComputePlan: positive ANE ledger delta accepts immediately!
        #expect(NeuralEnginePlacementVerifier.evaluate(
            model: .localCleanup,
            before: Self.snapshot(neuralMiB: 0),
            after: Self.snapshot(neuralMiB: 1098),
            minDelta: minDelta,
            isolatedFloor: isolatedFloor,
            coResidentFloor: coResidentFloor,
            peerResident: false,
            peerIsIdle: true,
            hasTrustedPlan: false,
            hasRuntimeVerification: false,
            observedNonZeroLedgerOnOS: false,
            allowOnDemandComputePlan: true,
            enforceOnHardware: true
        ) == .accepted(.ledgerDelta))

        // 2. Hypothetical OS reporting 0 neural ledger (never observed non-zero) triggers lazy `.needsComputePlan`.
        #expect(NeuralEnginePlacementVerifier.evaluate(
            model: .localCleanup,
            before: Self.snapshot(neuralMiB: 0),
            after: Self.snapshot(neuralMiB: 0),
            minDelta: minDelta,
            isolatedFloor: isolatedFloor,
            coResidentFloor: coResidentFloor,
            peerResident: false,
            peerIsIdle: true,
            hasTrustedPlan: false,
            hasRuntimeVerification: false,
            observedNonZeroLedgerOnOS: false,
            allowOnDemandComputePlan: true,
            enforceOnHardware: true
        ) == .needsComputePlan)

        // 3. Isolated surface reuse without prior runtime/plan evidence triggers lazy `.needsComputePlan`.
        #expect(NeuralEnginePlacementVerifier.evaluate(
            model: .localCleanup,
            before: Self.snapshot(neuralMiB: 1098),
            after: Self.snapshot(neuralMiB: 1098),
            minDelta: minDelta,
            isolatedFloor: isolatedFloor,
            coResidentFloor: coResidentFloor,
            peerResident: false,
            peerIsIdle: true,
            hasTrustedPlan: false,
            hasRuntimeVerification: false,
            observedNonZeroLedgerOnOS: true,
            allowOnDemandComputePlan: true,
            enforceOnHardware: true
        ) == .needsComputePlan)

        // 4. Once runtime verification was recorded from step 1, subsequent surface reuse accepts without any plan!
        #expect(NeuralEnginePlacementVerifier.evaluate(
            model: .localCleanup,
            before: Self.snapshot(neuralMiB: 1098),
            after: Self.snapshot(neuralMiB: 1098),
            minDelta: minDelta,
            isolatedFloor: isolatedFloor,
            coResidentFloor: coResidentFloor,
            peerResident: false,
            peerIsIdle: true,
            hasTrustedPlan: false,
            hasRuntimeVerification: true,
            observedNonZeroLedgerOnOS: true,
            allowOnDemandComputePlan: true,
            enforceOnHardware: true
        ) == .accepted(.isolatedFloor))
    }

    @Test("Clear Local prefill warmup marker tracks independently from decode and clears together")
    func clearLocalPrefillWarmupMarkerLifecycle() throws {
        let suite = "test.localcleanup.prefill.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("prefill-marker-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let decodeURL = tmp.appendingPathComponent("decode.txt")
        let prefillURL = tmp.appendingPathComponent("prefill.txt")
        let marker = "sha-v42"
        let os = "Version 27.3"
        let build = "42"

        #expect(LocalCleanupModelStore.isKeyboardRuntimeWarmed(
            for: marker, osVersion: os, build: build, markerURL: decodeURL, defaults: defaults
        ) == false)
        #expect(LocalCleanupModelStore.isKeyboardPrefillWarmed(
            for: marker, osVersion: os, build: build, markerURL: prefillURL, defaults: defaults
        ) == false)

        // Marking decode warmed leaves prefill unwarmed so Stage 2 and background prefill stay decoupled.
        LocalCleanupModelStore.markKeyboardRuntimeWarmed(
            for: marker, osVersion: os, build: build, markerURL: decodeURL, defaults: defaults
        )
        #expect(LocalCleanupModelStore.isKeyboardRuntimeWarmed(
            for: marker, osVersion: os, build: build, markerURL: decodeURL, defaults: defaults
        ) == true)
        #expect(LocalCleanupModelStore.isKeyboardPrefillWarmed(
            for: marker, osVersion: os, build: build, markerURL: prefillURL, defaults: defaults
        ) == false)

        // Marking prefill warmed verifies both defaults key and local marker file.
        LocalCleanupModelStore.markKeyboardPrefillWarmed(
            for: marker, osVersion: os, build: build, markerURL: prefillURL, defaults: defaults
        )
        #expect(LocalCleanupModelStore.isKeyboardPrefillWarmed(
            for: marker, osVersion: os, build: build, markerURL: prefillURL, defaults: defaults
        ) == true)
        // Build or OS bump invalidates prefill marker automatically.
        #expect(LocalCleanupModelStore.isKeyboardPrefillWarmed(
            for: marker, osVersion: os, build: "43", markerURL: prefillURL, defaults: defaults
        ) == false)
        // Evicting Library/Caches marker invalidates prefill even when App Group defaults still match.
        try FileManager.default.removeItem(at: prefillURL)
        #expect(LocalCleanupModelStore.isKeyboardPrefillWarmed(
            for: marker, osVersion: os, build: build, markerURL: prefillURL, defaults: defaults
        ) == false)

        // Re-mark and confirm clearKeyboardRuntimeWarmup removes both decode and prefill markers.
        LocalCleanupModelStore.markKeyboardPrefillWarmed(
            for: marker, osVersion: os, build: build, markerURL: prefillURL, defaults: defaults
        )
        LocalCleanupModelStore.clearKeyboardRuntimeWarmup(
            markerURL: decodeURL,
            prefillMarkerURL: prefillURL,
            defaults: defaults
        )
        #expect(LocalCleanupModelStore.isKeyboardRuntimeWarmed(
            for: marker, osVersion: os, build: build, markerURL: decodeURL, defaults: defaults
        ) == false)
        #expect(LocalCleanupModelStore.isKeyboardPrefillWarmed(
            for: marker, osVersion: os, build: build, markerURL: prefillURL, defaults: defaults
        ) == false)
        #expect(!FileManager.default.fileExists(atPath: decodeURL.path))
        #expect(!FileManager.default.fileExists(atPath: prefillURL.path))

        // Background prefill headroom gate requires >= 72 MiB available and >= 131 MiB process limit.
        let comfortable = CohereNanoModelStore.KeyboardMemorySnapshot(
            footprint: 58 << 20, available: 73 << 20, neural: 0, hasTaskVMInfo: true
        )
        let tight = CohereNanoModelStore.KeyboardMemorySnapshot(
            footprint: 62 << 20, available: 69 << 20, neural: 0, hasTaskVMInfo: true
        )
        let constrainedLimit = CohereNanoModelStore.KeyboardMemorySnapshot(
            footprint: 20 << 20, available: 80 << 20, neural: 0, hasTaskVMInfo: true
        )
        #expect(LocalCleanupModelStore.allowsKeyboardBackgroundPrefillCompile(
            snapshot: comfortable, allowUnconstrainedZeroTelemetry: false
        ) == true)
        #expect(LocalCleanupModelStore.allowsKeyboardBackgroundPrefillCompile(
            snapshot: tight, allowUnconstrainedZeroTelemetry: false
        ) == false)
        #expect(LocalCleanupModelStore.allowsKeyboardBackgroundPrefillCompile(
            snapshot: constrainedLimit, allowUnconstrainedZeroTelemetry: false
        ) == false)
    }

    @Test("Clear Local loadPlan splits cold keyboard decode from background prefill and parallelizes warm reloads")
    func clearLocalLoadPlanAndBackgroundPrefillGates() async throws {
        // 1. Keyboard cold Stage 2: decode only, sequential.
        #expect(LocalCleanupRuntimeCache.loadPlan(
            isColdCompile: true,
            isPrefillWarmed: false,
            deferColdPrefill: true
        ) == .init(shouldLoadPrefill: false, parallelMultiFunctionLoad: false))

        // 2. Keyboard warm reload BEFORE background prefill completes: decode only (never stalls live dictation).
        #expect(LocalCleanupRuntimeCache.loadPlan(
            isColdCompile: false,
            isPrefillWarmed: false,
            deferColdPrefill: true
        ) == .init(shouldLoadPrefill: false, parallelMultiFunctionLoad: false))

        // 3. Keyboard warm reload AFTER background prefill completes: decode || prefill in parallel!
        #expect(LocalCleanupRuntimeCache.loadPlan(
            isColdCompile: false,
            isPrefillWarmed: true,
            deferColdPrefill: true
        ) == .init(shouldLoadPrefill: true, parallelMultiFunctionLoad: true))

        // 4. Non-extension cold compile (e.g. companion / CLI): load both sequentially.
        #expect(LocalCleanupRuntimeCache.loadPlan(
            isColdCompile: true,
            isPrefillWarmed: false,
            deferColdPrefill: false
        ) == .init(shouldLoadPrefill: true, parallelMultiFunctionLoad: false))

        // 5. Non-extension warm reload: load both in parallel.
        #expect(LocalCleanupRuntimeCache.loadPlan(
            isColdCompile: false,
            isPrefillWarmed: true,
            deferColdPrefill: false
        ) == .init(shouldLoadPrefill: true, parallelMultiFunctionLoad: true))

        // 6. shouldMarkRuntimeWarmed respects requirePrefill so deferred Stage 2 marks decode warmed
        //    while non-deferred full warmups keep PR #50's strict check.
        #expect(LocalCleanupRuntimeCache.shouldMarkRuntimeWarmed(
            declaredPrefillChunkLen: 64,
            supportsChunkedPrefill: false,
            requirePrefill: false
        ) == true)
        #expect(LocalCleanupRuntimeCache.shouldMarkRuntimeWarmed(
            declaredPrefillChunkLen: 64,
            supportsChunkedPrefill: false,
            requirePrefill: true
        ) == false)

        // 7. Background prefill gate skips cleanly when unwarmed, already warmed, single-function,
        //    aborted, or when another Core ML load holds `withSerializedLoad` (non-blocking!).
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("bg-prefill-gates-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let dummyFile = tmp.appendingPathComponent("dummy")
        try Data("x".utf8).write(to: dummyFile)
        let multiMeta = tmp.appendingPathComponent("meta-multi.json")
        try Data(#"{"prefill_chunk_len":64}"#.utf8).write(to: multiMeta)
        let singleMeta = tmp.appendingPathComponent("meta-single.json")
        try Data(#"{"prefill_chunk_len":0}"#.utf8).write(to: singleMeta)

        func makeInstalled(meta: URL) -> LocalCleanupModelStore.Installed {
            LocalCleanupModelStore.Installed(
                directory: tmp,
                model: tmp,
                embedTokens: dummyFile,
                embedDType: .int8,
                embedScales: dummyFile,
                ropeCosFull: dummyFile,
                ropeSinFull: dummyFile,
                ropeCosSliding: nil,
                ropeSinSliding: nil,
                tokenizer: dummyFile,
                tokenizerCache: nil,
                metadata: meta,
                licenses: nil,
                marker: "bg-prefill-marker-\(UUID().uuidString)"
            )
        }

        let multiInstalled = makeInstalled(meta: multiMeta)
        let singleInstalled = makeInstalled(meta: singleMeta)

        // Decode not yet warmed -> skip.
        let unwarmedCache = LocalCleanupRuntimeCache(
            coordinator: OnDeviceModelCoordinator(),
            isRuntimeWarmed: { _ in false },
            isPrefillWarmed: { _ in false },
            deferColdPrefill: true
        )
        #expect(await unwarmedCache.prewarmPrefillInBackgroundIfNeeded(installed: multiInstalled) == false)

        // Prefill already warmed -> skip.
        let alreadyWarmedCache = LocalCleanupRuntimeCache(
            coordinator: OnDeviceModelCoordinator(),
            isRuntimeWarmed: { _ in true },
            isPrefillWarmed: { _ in true },
            deferColdPrefill: true
        )
        #expect(await alreadyWarmedCache.prewarmPrefillInBackgroundIfNeeded(installed: multiInstalled) == false)

        // Single-function bundle -> skip.
        let singleFuncCache = LocalCleanupRuntimeCache(
            coordinator: OnDeviceModelCoordinator(),
            isRuntimeWarmed: { _ in true },
            isPrefillWarmed: { _ in false },
            deferColdPrefill: true
        )
        #expect(await singleFuncCache.prewarmPrefillInBackgroundIfNeeded(installed: singleInstalled) == false)

        // Aborted before load -> skip.
        #expect(await singleFuncCache.prewarmPrefillInBackgroundIfNeeded(
            installed: multiInstalled,
            shouldAbortBeforeLoad: { true }
        ) == false)

        // Peer Core ML load holding serialized load lock -> immediately returns false without blocking!
        let busyCoordinator = OnDeviceModelCoordinator()
        let busyCache = LocalCleanupRuntimeCache(
            coordinator: busyCoordinator,
            isRuntimeWarmed: { _ in true },
            isPrefillWarmed: { _ in false },
            deferColdPrefill: true
        )
        let entered = AsyncStream<Void>.makeStream()
        let releaseGate = AsyncStream<Void>.makeStream()
        let holder = Task {
            try await busyCoordinator.withSerializedLoad {
                entered.continuation.yield()
                for await _ in releaseGate.stream { break }
            }
        }
        for await _ in entered.stream { break }
        #expect(await busyCache.prewarmPrefillInBackgroundIfNeeded(installed: multiInstalled) == false)
        releaseGate.continuation.yield()
        releaseGate.continuation.finish()
        try await holder.value

        // Companion cold Clear Speech compile active -> background prefill defers cleanly without contending.
        let companionBusyCache = LocalCleanupRuntimeCache(
            coordinator: OnDeviceModelCoordinator(),
            isRuntimeWarmed: { _ in true },
            isPrefillWarmed: { _ in false },
            isCompanionWarmupInProgress: { true },
            deferColdPrefill: true
        )
        #expect(await companionBusyCache.prewarmPrefillInBackgroundIfNeeded(installed: multiInstalled) == false)

        // Companion holds ANE compile lease -> background prefill defers cleanly without touching MLModel.
        let leaseDir = tmp.appendingPathComponent("lease-dir", isDirectory: true)
        let companionLease = try #require(
            OnDeviceANECompileLease.tryAcquire(owner: .companionSpeech, directory: leaseDir)
        )
        defer { OnDeviceANECompileLease.release(companionLease) }
        let leaseContendedCache = LocalCleanupRuntimeCache(
            coordinator: OnDeviceModelCoordinator(),
            isRuntimeWarmed: { _ in true },
            isPrefillWarmed: { _ in false },
            setPrefillWarmupInProgress: { _ in },
            isCompanionWarmupInProgress: { false },
            tryAcquirePrefillLease: {
                OnDeviceANECompileLease.tryAcquire(owner: .keyboardPrefill, directory: leaseDir)
            },
            releasePrefillLease: { OnDeviceANECompileLease.release($0) },
            deferColdPrefill: true
        )
        #expect(await leaseContendedCache.prewarmPrefillInBackgroundIfNeeded(installed: multiInstalled) == false)
    }

    @Test("OnDeviceANECompileLease enforces kernel-atomic single-winner acquisition, token-scoped release, and TTL expiry")
    func aneCompileLeaseMutualExclusionAndTTL() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ane-lease-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        #expect(OnDeviceANECompileLease.activeOwner(now: t0, directory: dir) == nil)

        // 1. Acquire by keyboard prefill blocks companion until released or expired.
        let kbToken = try #require(
            OnDeviceANECompileLease.tryAcquire(owner: .keyboardPrefill, ttl: 90, now: t0, directory: dir)
        )
        #expect(OnDeviceANECompileLease.activeOwner(now: t0.addingTimeInterval(10), directory: dir) == .keyboardPrefill)
        #expect(OnDeviceANECompileLease.tryAcquire(owner: .companionSpeech, ttl: 90, now: t0.addingTimeInterval(10), directory: dir) == nil)

        // 2. Releasing with a mismatched token cannot steal or clear the live lease.
        let bogusToken = OnDeviceANECompileLease.Token(owner: .keyboardPrefill, directory: dir)
        OnDeviceANECompileLease.release(bogusToken)
        #expect(OnDeviceANECompileLease.activeOwner(now: t0.addingTimeInterval(20), directory: dir) == .keyboardPrefill)

        // 3. Expired lease (>= 90s) allows clean takeover without prior release.
        let companionToken = try #require(
            OnDeviceANECompileLease.tryAcquire(owner: .companionSpeech, ttl: 90, now: t0.addingTimeInterval(90), directory: dir)
        )
        #expect(OnDeviceANECompileLease.activeOwner(now: t0.addingTimeInterval(100), directory: dir) == .companionSpeech)

        // Old keyboard token releasing late cannot clear companion's newer lease.
        OnDeviceANECompileLease.release(kbToken)
        #expect(OnDeviceANECompileLease.activeOwner(now: t0.addingTimeInterval(100), directory: dir) == .companionSpeech)

        // Matching release clears cleanly.
        OnDeviceANECompileLease.release(companionToken)
        #expect(OnDeviceANECompileLease.activeOwner(now: t0.addingTimeInterval(100), directory: dir) == nil)

        // 4. Simultaneous concurrent acquires across 16 tasks produce strictly 1 winner per round.
        for _ in 0..<10 {
            let winners: [OnDeviceANECompileLease.Token] = await withTaskGroup(of: OnDeviceANECompileLease.Token?.self) { group in
                for i in 0..<16 {
                    let owner: OnDeviceANECompileLease.Owner = (i % 2 == 0) ? .keyboardPrefill : .companionSpeech
                    group.addTask {
                        OnDeviceANECompileLease.tryAcquire(owner: owner, ttl: 90, now: t0, directory: dir)
                    }
                }
                var acquired: [OnDeviceANECompileLease.Token] = []
                for await token in group {
                    if let token { acquired.append(token) }
                }
                return acquired
            }
            #expect(winners.count == 1)
            OnDeviceANECompileLease.release(winners[0])
        }
    }

    @Test("Cross-process prefill and companion warmup in-progress flags honor TTL and cleanup markers")
    func crossProcessWarmupInProgressFlags() throws {
        let suite = "test.cleardictation.crossProcessWarmup.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }

        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("cross-process-warmup-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let prefillMarker = tmp.appendingPathComponent("prefill-warmed.txt")

        let t0 = Date(timeIntervalSince1970: 1_700_000_000)

        // 1. Keyboard background prefill in-progress flag: active -> expires at 90 s -> cleared by mark/clear.
        #expect(LocalCleanupModelStore.isKeyboardPrefillWarmupInProgress(now: t0, defaults: defaults) == false)
        LocalCleanupModelStore.setKeyboardPrefillWarmupInProgress(true, now: t0, defaults: defaults)
        #expect(LocalCleanupModelStore.isKeyboardPrefillWarmupInProgress(now: t0.addingTimeInterval(30), defaults: defaults) == true)
        #expect(LocalCleanupModelStore.isKeyboardPrefillWarmupInProgress(now: t0.addingTimeInterval(91), defaults: defaults) == false)

        // Marking prefill warmed clears the in-progress timestamp and records the cross-process token.
        LocalCleanupModelStore.setKeyboardPrefillWarmupInProgress(true, now: t0, defaults: defaults)
        #expect(LocalCleanupModelStore.isKeyboardPrefillWarmupRecorded(
            for: "marker-a", osVersion: "iOS 27.3", build: "203", defaults: defaults
        ) == false)
        LocalCleanupModelStore.markKeyboardPrefillWarmed(
            for: "marker-a", osVersion: "iOS 27.3", build: "203", markerURL: prefillMarker, defaults: defaults
        )
        #expect(LocalCleanupModelStore.isKeyboardPrefillWarmupInProgress(now: t0.addingTimeInterval(5), defaults: defaults) == false)
        #expect(LocalCleanupModelStore.isKeyboardPrefillWarmupRecorded(
            for: "marker-a", osVersion: "iOS 27.3", build: "203", defaults: defaults
        ) == true)

        // Clearing runtime warmup clears both recorded prefill token and any active in-progress flag.
        LocalCleanupModelStore.setKeyboardPrefillWarmupInProgress(true, now: t0, defaults: defaults)
        LocalCleanupModelStore.clearKeyboardRuntimeWarmup(
            markerURL: tmp.appendingPathComponent("decode-warmed.txt"),
            prefillMarkerURL: prefillMarker,
            defaults: defaults
        )
        #expect(LocalCleanupModelStore.isKeyboardPrefillWarmupInProgress(now: t0.addingTimeInterval(5), defaults: defaults) == false)
        #expect(LocalCleanupModelStore.isKeyboardPrefillWarmupRecorded(
            for: "marker-a", osVersion: "iOS 27.3", build: "203", defaults: defaults
        ) == false)

        // 2. Companion Clear Speech cold warmup in-progress flag: active -> expires at 90 s -> cleared explicitly.
        #expect(CohereNanoModelStore.isCompanionWarmupInProgress(now: t0, defaults: defaults) == false)
        CohereNanoModelStore.setCompanionWarmupInProgress(true, now: t0, defaults: defaults)
        #expect(CohereNanoModelStore.isCompanionWarmupInProgress(now: t0.addingTimeInterval(45), defaults: defaults) == true)
        #expect(CohereNanoModelStore.isCompanionWarmupInProgress(now: t0.addingTimeInterval(90), defaults: defaults) == false)
        CohereNanoModelStore.setCompanionWarmupInProgress(false, defaults: defaults)
        #expect(CohereNanoModelStore.isCompanionWarmupInProgress(now: t0.addingTimeInterval(5), defaults: defaults) == false)
    }

    @Test("resolvePrefillCandidate retries sequentially on parallel contention or transient sequential miss and honors cancellation")
    func resolvePrefillCandidateRetryAndCachePolicy() {
        // 1. Parallel load succeeds and validates -> never triggers sequential fallback.
        var seqCalls = 0
        let r1 = LocalCleanupRuntime.resolvePrefillCandidate(
            parallelCandidate: "ok",
            usedParallelLoad: true,
            isCancelled: { false },
            loadSequentially: {
                seqCalls += 1
                return "retry"
            },
            validate: { $0 == "ok" }
        )
        #expect(r1 == "ok")
        #expect(seqCalls == 0)

        // 2. Parallel load returns nil (transient contention with decode) -> retries sequentially once and recovers.
        seqCalls = 0
        let r2 = LocalCleanupRuntime.resolvePrefillCandidate(
            parallelCandidate: Optional<String>.none,
            usedParallelLoad: true,
            isCancelled: { false },
            loadSequentially: {
                seqCalls += 1
                return "recovered"
            },
            validate: { $0 == "recovered" }
        )
        #expect(r2 == "recovered")
        #expect(seqCalls == 1)

        // 3. Parallel load returns invalid shape (deterministic) -> returns nil immediately without retrying.
        seqCalls = 0
        let r3 = LocalCleanupRuntime.resolvePrefillCandidate(
            parallelCandidate: "bad",
            usedParallelLoad: true,
            isCancelled: { false },
            loadSequentially: {
                seqCalls += 1
                return "good"
            },
            validate: { $0 == "good" }
        )
        #expect(r3 == nil)
        #expect(seqCalls == 0)

        // 3b. Sequential load returns invalid shape (deterministic) -> returns nil immediately without retrying.
        seqCalls = 0
        let r3b = LocalCleanupRuntime.resolvePrefillCandidate(
            parallelCandidate: Optional<String>.none,
            usedParallelLoad: false,
            isCancelled: { false },
            loadSequentially: {
                seqCalls += 1
                return "bad"
            },
            validate: { $0 == "good" }
        )
        #expect(r3b == nil)
        #expect(seqCalls == 1)

        // 4. Sequential load hits transient failure on attempt 1 -> retries once and recovers on attempt 2.
        seqCalls = 0
        let r4 = LocalCleanupRuntime.resolvePrefillCandidate(
            parallelCandidate: Optional<String>.none,
            usedParallelLoad: false,
            isCancelled: { false },
            loadSequentially: {
                seqCalls += 1
                return seqCalls == 1 ? nil : "second-try"
            },
            validate: { $0 == "second-try" }
        )
        #expect(r4 == "second-try")
        #expect(seqCalls == 2)

        // 5. Cancellation skips retry immediately.
        seqCalls = 0
        let r5 = LocalCleanupRuntime.resolvePrefillCandidate(
            parallelCandidate: Optional<String>.none,
            usedParallelLoad: true,
            isCancelled: { true },
            loadSequentially: {
                seqCalls += 1
                return "should-not-run"
            },
            validate: { _ in true }
        )
        #expect(r5 == nil)
        #expect(seqCalls == 0)

        // 6. Never caches a decode-only runtime when prefill was required.
        #expect(LocalCleanupRuntimeCache.shouldCacheLoadedRuntime(
            declaredPrefillChunkLen: 64,
            supportsChunkedPrefill: false,
            requirePrefill: true
        ) == false)
        #expect(LocalCleanupRuntimeCache.shouldCacheLoadedRuntime(
            declaredPrefillChunkLen: 64,
            supportsChunkedPrefill: true,
            requirePrefill: true
        ) == true)
        #expect(LocalCleanupRuntimeCache.shouldCacheLoadedRuntime(
            declaredPrefillChunkLen: 0,
            supportsChunkedPrefill: false,
            requirePrefill: true
        ) == true)
    }

    @Test("isKeyboardFullyWarmed requires both decode and prefill markers for multi-function bundles and gates speculative warm prewarm")
    func keyboardFullyWarmedAndSpeculativePrefillGate() async throws {
        let suite = "test.localcleanup.fullyWarmed.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("fully-warmed-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let modelDir = tmp.appendingPathComponent("ClearLocalCleanup.mlmodelc", isDirectory: true)
        try FileManager.default.createDirectory(at: modelDir, withIntermediateDirectories: true)
        for name in [
            LocalCleanupModelStore.embedTokensName,
            LocalCleanupModelStore.embedScalesName,
            LocalCleanupModelStore.ropeCosFullName,
            LocalCleanupModelStore.ropeSinFullName,
            LocalCleanupModelStore.ropeCosSlidingName,
            LocalCleanupModelStore.ropeSinSlidingName,
            LocalCleanupModelStore.tokenizerName,
        ] {
            try Data("x".utf8).write(to: tmp.appendingPathComponent(name))
        }
        let metaURL = tmp.appendingPathComponent(LocalCleanupModelStore.metadataName)
        try Data(#"{"prefill_chunk_len":64}"#.utf8).write(to: metaURL)
        let marker = "local:fully-warmed-test"
        try Data(marker.utf8).write(to: tmp.appendingPathComponent(LocalCleanupModelStore.completeMarker))

        let decodeMarkerURL = tmp.appendingPathComponent("decode.txt")
        let prefillMarkerURL = tmp.appendingPathComponent("prefill.txt")
        let os = "Version 27.3"
        let build = "211"

        // Decode-only warmed is NOT fully warmed for a prefill-capable model.
        LocalCleanupModelStore.markKeyboardRuntimeWarmed(
            for: marker, osVersion: os, build: build, markerURL: decodeMarkerURL, defaults: defaults
        )
        #expect(LocalCleanupModelStore.isKeyboardFullyWarmed(
            in: tmp,
            osVersion: os,
            build: build,
            markerURL: decodeMarkerURL,
            prefillMarkerURL: prefillMarkerURL,
            defaults: defaults
        ) == false)

        // Marking prefill warmed makes it fully warmed.
        LocalCleanupModelStore.markKeyboardPrefillWarmed(
            for: marker, osVersion: os, build: build, markerURL: prefillMarkerURL, defaults: defaults
        )
        #expect(LocalCleanupModelStore.isKeyboardFullyWarmed(
            in: tmp,
            osVersion: os,
            build: build,
            markerURL: decodeMarkerURL,
            prefillMarkerURL: prefillMarkerURL,
            defaults: defaults
        ) == true)

        // Removing the prefill marker reverts isKeyboardFullyWarmed to false and blocks speculative
        // recording-time prewarmWarmIfCoResident so live recording never triggers a cold prefill compile.
        try FileManager.default.removeItem(at: prefillMarkerURL)
        #expect(LocalCleanupModelStore.isKeyboardFullyWarmed(
            in: tmp,
            osVersion: os,
            build: build,
            markerURL: decodeMarkerURL,
            prefillMarkerURL: prefillMarkerURL,
            defaults: defaults
        ) == false)

        let installed = try #require(LocalCleanupModelStore.installed(in: tmp))
        let cache = LocalCleanupRuntimeCache(
            coordinator: OnDeviceModelCoordinator(),
            isRuntimeWarmed: { _ in true },
            isPrefillWarmed: { _ in false },
            deferColdPrefill: false
        )
        #expect(await cache.prewarmWarmIfCoResident(installed: installed) == false)

        // Single-function bundle (prefill_chunk_len == 0) only needs the decode marker.
        try Data(#"{"prefill_chunk_len":0}"#.utf8).write(to: metaURL)
        #expect(LocalCleanupModelStore.isKeyboardFullyWarmed(
            in: tmp,
            osVersion: os,
            build: build,
            markerURL: decodeMarkerURL,
            prefillMarkerURL: prefillMarkerURL,
            defaults: defaults
        ) == true)

        // Companion shared-defaults check (isKeyboardFullWarmupRecorded) mirrors keyboard requirement:
        // multi-function requires both decode and prefill recorded tokens, single-function only decode.
        try Data(#"{"prefill_chunk_len":64}"#.utf8).write(to: metaURL)
        LocalCleanupModelStore.clearKeyboardRuntimeWarmup(
            markerURL: decodeMarkerURL,
            prefillMarkerURL: prefillMarkerURL,
            defaults: defaults
        )
        LocalCleanupModelStore.markKeyboardRuntimeWarmed(
            for: marker, osVersion: os, build: build, markerURL: decodeMarkerURL, defaults: defaults
        )
        #expect(LocalCleanupModelStore.isKeyboardFullWarmupRecorded(
            in: tmp, osVersion: os, build: build, defaults: defaults
        ) == false)
        LocalCleanupModelStore.markKeyboardPrefillWarmed(
            for: marker, osVersion: os, build: build, markerURL: prefillMarkerURL, defaults: defaults
        )
        #expect(LocalCleanupModelStore.isKeyboardFullWarmupRecorded(
            in: tmp, osVersion: os, build: build, defaults: defaults
        ) == true)

        // Cloud fallback gate blocks cold Clear Cleanup inside the keyboard extension while allowing
        // warmed keyboard runtimes and non-extension callers.
        #expect(LocalCleanupModelStore.allowsKeyboardCloudFallback(isAppExtension: true, isFullyWarmed: false) == false)
        #expect(LocalCleanupModelStore.allowsKeyboardCloudFallback(isAppExtension: true, isFullyWarmed: true) == true)
        #expect(LocalCleanupModelStore.allowsKeyboardCloudFallback(isAppExtension: false, isFullyWarmed: false) == true)

        // Ephemeral (uncached) active inference remains visible to OnDeviceModelCoordinator peer checks.
        let coord = OnDeviceModelCoordinator()
        coord.setResident(false, for: .localCleanup)
        #expect(coord.peerStatus(excluding: .cohereKeyboard) == .init(resident: false, allIdle: true))
        coord.beginInference(for: .localCleanup)
        #expect(coord.peerStatus(excluding: .cohereKeyboard) == .init(resident: true, allIdle: false))
        coord.endInference(for: .localCleanup)
        #expect(coord.peerStatus(excluding: .cohereKeyboard) == .init(resident: false, allIdle: true))
    }
}

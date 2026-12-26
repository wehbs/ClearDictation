import ClearDictationKit
import Foundation
import Testing

/// Regression tests for `CohereNanoLoadGuard` leak prevention and `KeyboardLocalSTTRunner`
/// memory/duration gating.
@Suite("KeyboardLocalSTTRunner & LoadGuard")
struct KeyboardLocalSTTRunnerTests {

    @Test("Cancelled or failed load never leaks loading flag into a false memory lockout")
    func cancelledLoadDoesNotTriggerFalseMemoryLockout() {
        let prefix = "test.cleardictation.runner.guard.\(UUID().uuidString)"
        let loadGuard = CohereNanoLoadGuard(suiteName: nil, keyPrefix: prefix, build: "25")
        defer { loadGuard.reset() }

        // Simulate 5 repeated cancelled/failed loads that properly unwind via defer { finishLoad(succeeded: false) }.
        for _ in 0..<5 {
            loadGuard.beginLoad()
            loadGuard.finishLoad(succeeded: false)
            // Next process launch must see loading == false and never trip lockout.
            loadGuard.noteLaunch()
            #expect(loadGuard.lastLoadWasInterrupted == false)
        }
    }

    @Test("Two consecutive genuine process kills trip lockout, and a newer build auto-clears it")
    func twoStrikeLockoutAndBuildAutoReset() {
        let prefix = "test.cleardictation.runner.lockout.\(UUID().uuidString)"
        let build25 = CohereNanoLoadGuard(suiteName: nil, keyPrefix: prefix, build: "25")
        defer { build25.reset() }

        // Strike 1: process killed mid-load (no finishLoad).
        build25.beginLoad()
        build25.noteLaunch()
        #expect(build25.lastLoadWasInterrupted == false)

        // Strike 2: second consecutive kill mid-load -> paused for this build.
        build25.beginLoad()
        build25.noteLaunch()
        #expect(build25.lastLoadWasInterrupted == true)

        // New build automatically gets a clean slate.
        let build26 = CohereNanoLoadGuard(suiteName: nil, keyPrefix: prefix, build: "26")
        #expect(build26.lastLoadWasInterrupted == false)
    }

    @Test("Memory budget rejects constrained host keyboards and clips over 35 seconds")
    func keyboardMemoryBudgetGates() {
        let mb: UInt64 = 1 << 20

        // Typical 8 GB+ iPhone keyboard (177 MB limit, 110 MB free): safe to load & transcribe.
        let healthy = CohereNanoModelStore.KeyboardMemorySnapshot(
            footprint: 67 * mb,
            available: 110 * mb,
            neural: 0
        )
        #expect(CohereNanoModelStore.allowsKeyboardModelLoad(snapshot: healthy) == true)
        #expect(CohereNanoModelStore.allowsKeyboardTranscription(audioSeconds: 15, snapshot: healthy) == true)
        #expect(CohereNanoModelStore.allowsKeyboardTranscription(audioSeconds: 35, snapshot: healthy) == true)
        #expect(CohereNanoModelStore.allowsKeyboardTranscription(audioSeconds: 35.1, snapshot: healthy) == false)

        // Constrained keyboard (70 MB limit — e.g. 6 GB iPhone or strict host): must never attempt load.
        let constrained = CohereNanoModelStore.KeyboardMemorySnapshot(
            footprint: 20 * mb,
            available: 50 * mb,
            neural: 0
        )
        #expect(CohereNanoModelStore.allowsKeyboardModelLoad(snapshot: constrained) == false)
        #expect(CohereNanoModelStore.allowsKeyboardTranscription(audioSeconds: 5, snapshot: constrained) == false)

        // Healthy limit (160 MB) but currently only 35 MB free: do not start a 42 MB load spike,
        // yet an already-loaded model can still transcribe a short 10s clip (needs 25.25 MB).
        let busy = CohereNanoModelStore.KeyboardMemorySnapshot(
            footprint: 125 * mb,
            available: 35 * mb,
            neural: 220 * mb
        )
        #expect(CohereNanoModelStore.allowsKeyboardModelLoad(snapshot: busy) == false)
        #expect(CohereNanoModelStore.allowsKeyboardTranscription(audioSeconds: 10, snapshot: busy) == true)

        // Parallel warm-up requires >= 72 MB free (leaving 58–71 MB devices serialized after WKWebView).
        #expect(CohereNanoModelStore.allowsParallelKeyboardWarmup(snapshot: healthy) == true)
        let tightLoad = CohereNanoModelStore.KeyboardMemorySnapshot(
            footprint: 85 * mb,
            available: 65 * mb,
            neural: 0
        )
        #expect(CohereNanoModelStore.allowsKeyboardModelLoad(snapshot: tightLoad) == true)
        #expect(CohereNanoModelStore.allowsParallelKeyboardWarmup(snapshot: tightLoad) == false)
        #expect(CohereNanoModelStore.allowsParallelKeyboardWarmup(snapshot: constrained) == false)
    }

    @Test("Clean keyboard dismissal mid-load never triggers false-positive memory lockout")
    func cleanDismissalPreventsFalseMemoryLockout() {
        let prefix = "test.cleardictation.runner.dismiss.\(UUID().uuidString)"
        let loadGuard = CohereNanoLoadGuard(suiteName: nil, keyPrefix: prefix, build: "27")
        defer { loadGuard.reset() }

        // Simulate 4 back-to-back keyboard appearances where user dismisses while Core ML is loading
        // and iOS kills the backgrounded extension afterward (no finishLoad ever runs).
        for _ in 0..<4 {
            loadGuard.beginLoad()
            loadGuard.recordDiagnostic("Loading (40 MB used, 95 MB free / 135 MB limit)")
            loadGuard.markCleanDismissal()
            loadGuard.noteLaunch()
            #expect(loadGuard.lastLoadWasInterrupted == false)
        }
        #expect(loadGuard.lastDiagnostic?.contains("Loading") == true)
        loadGuard.reset()
        #expect(loadGuard.lastDiagnostic == nil)
    }

    @Test("Cached ANE plan verification is scoped to release SHA and clears on reset")
    func anePlanVerificationCacheLifecycle() {
        let suite = "test.cleardictation.ane.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }

        #expect(CohereNanoModelStore.isANEPlanVerified(for: "sha-v1", defaults: defaults) == false)
        CohereNanoModelStore.markANEPlanVerified(for: "sha-v1", defaults: defaults)
        #expect(CohereNanoModelStore.isANEPlanVerified(for: "sha-v1", defaults: defaults) == true)
        #expect(CohereNanoModelStore.isANEPlanVerified(for: "sha-v2", defaults: defaults) == false)

        CohereNanoModelStore.clearANEPlanVerification(defaults: defaults)
        #expect(CohereNanoModelStore.isANEPlanVerified(for: "sha-v1", defaults: defaults) == false)
    }

    @Test("Keyboard E5RT warm-up marker tracks model, OS, build, cache eviction, and model removal")
    func keyboardWarmupMarkerLifecycle() throws {
        let suite = "test.cleardictation.kb.e5rt.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }

        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("cleardictation-e5rt-marker-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let markerURL = dir.appendingPathComponent("e5rt-warmed.txt")

        #expect(CohereNanoModelStore.isKeyboardRuntimeWarmed(
            for: "sha-v1", osVersion: "iOS 27.2", build: "60", markerURL: markerURL, defaults: defaults
        ) == false)
        #expect(CohereNanoModelStore.isKeyboardWarmupRecorded(
            for: "sha-v1", osVersion: "iOS 27.2", build: "60", defaults: defaults
        ) == false)

        CohereNanoModelStore.markKeyboardRuntimeWarmed(
            for: "sha-v1", osVersion: "iOS 27.2", build: "60", markerURL: markerURL, defaults: defaults
        )
        #expect(CohereNanoModelStore.isKeyboardRuntimeWarmed(
            for: "sha-v1", osVersion: "iOS 27.2", build: "60", markerURL: markerURL, defaults: defaults
        ) == true)
        #expect(CohereNanoModelStore.isKeyboardWarmupRecorded(
            for: "sha-v1", osVersion: "iOS 27.2", build: "60", defaults: defaults
        ) == true)

        // App update (new build), iOS update, or model SHA change invalidates warm state.
        #expect(CohereNanoModelStore.isKeyboardRuntimeWarmed(
            for: "sha-v1", osVersion: "iOS 27.2", build: "61", markerURL: markerURL, defaults: defaults
        ) == false)
        #expect(CohereNanoModelStore.isKeyboardWarmupRecorded(
            for: "sha-v1", osVersion: "iOS 27.2", build: "61", defaults: defaults
        ) == false)
        #expect(CohereNanoModelStore.isKeyboardRuntimeWarmed(
            for: "sha-v1", osVersion: "iOS 27.3", build: "60", markerURL: markerURL, defaults: defaults
        ) == false)
        #expect(CohereNanoModelStore.isKeyboardRuntimeWarmed(
            for: "sha-v2", osVersion: "iOS 27.2", build: "60", markerURL: markerURL, defaults: defaults
        ) == false)

        // OS eviction of Library/Caches clears local marker -> keyboard detects cold compile again.
        try FileManager.default.removeItem(at: markerURL)
        #expect(CohereNanoModelStore.isKeyboardRuntimeWarmed(
            for: "sha-v1", osVersion: "iOS 27.2", build: "60", markerURL: markerURL, defaults: defaults
        ) == false)

        // Active warm-up progress flag sets, expires after 90 s, and clears when marked warmed or cleared.
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        CohereNanoModelStore.setKeyboardWarmupInProgress(true, now: t0, defaults: defaults)
        #expect(CohereNanoModelStore.isKeyboardWarmupInProgress(now: t0.addingTimeInterval(15), defaults: defaults) == true)
        #expect(CohereNanoModelStore.isKeyboardWarmupInProgress(now: t0.addingTimeInterval(95), defaults: defaults) == false)

        // Re-marking and clearing (model removal/reinstall) clears both local and App Group tokens.
        CohereNanoModelStore.markKeyboardRuntimeWarmed(
            for: "sha-v1", osVersion: "iOS 27.2", build: "60", markerURL: markerURL, defaults: defaults
        )
        #expect(CohereNanoModelStore.isKeyboardWarmupInProgress(now: t0.addingTimeInterval(15), defaults: defaults) == false)
        CohereNanoModelStore.clearKeyboardRuntimeWarmup(markerURL: markerURL, defaults: defaults)
        #expect(CohereNanoModelStore.isKeyboardRuntimeWarmed(
            for: "sha-v1", osVersion: "iOS 27.2", build: "60", markerURL: markerURL, defaults: defaults
        ) == false)
        #expect(CohereNanoModelStore.isKeyboardWarmupRecorded(
            for: "sha-v1", osVersion: "iOS 27.2", build: "60", defaults: defaults
        ) == false)
    }

    @Test("WAV duration estimator reads actual header byte rate for both 16 kHz and 8 kHz Bluetooth HFP files")
    @MainActor
    func wavDurationEstimatorReadsHeaderByteRate() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("cleardictation-wav-dur-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let wav16k = dir.appendingPathComponent("16k.wav")
        let writer16 = try AudioWAVWriter(url: wav16k, sampleRate: 16_000)
        writer16.append(pcm16Data: Data(repeating: 0, count: 16_000 * 2 * 4)) // 4.0 s
        _ = writer16.finish()
        let dur16 = KeyboardLocalSTTRunner.estimatedPCM16DurationSeconds(at: wav16k)
        #expect(abs(dur16 - 4.0) < 0.01)

        let wav8k = dir.appendingPathComponent("8k.wav")
        let writer8 = try AudioWAVWriter(url: wav8k, sampleRate: 8_000)
        writer8.append(pcm16Data: Data(repeating: 0, count: 8_000 * 2 * 40)) // 40.0 s at 8 kHz (640 KB)
        _ = writer8.finish()
        let dur8 = KeyboardLocalSTTRunner.estimatedPCM16DurationSeconds(at: wav8k)
        #expect(abs(dur8 - 40.0) < 0.05)
        // Ensures 40 s Bluetooth HFP clip is NOT underestimated as 20 s for single-window cap,
        // while chunked transcription safely allows > 35 s clips when memory headroom is healthy.
        #expect(CohereNanoModelStore.allowsKeyboardTranscription(audioSeconds: dur8) == false)
        let mb: UInt64 = 1 << 20
        let healthy = CohereNanoModelStore.KeyboardMemorySnapshot(footprint: 67 * mb, available: 110 * mb, neural: 0)
        let tight = CohereNanoModelStore.KeyboardMemorySnapshot(footprint: 145 * mb, available: 20 * mb, neural: 0)
        #expect(CohereNanoModelStore.allowsKeyboardChunkedTranscription(audioSeconds: 60, snapshot: healthy) == true)
        #expect(CohereNanoModelStore.allowsKeyboardChunkedTranscription(audioSeconds: 60, snapshot: tight) == false)
    }

    @Test("Memory warning cooldown gates speculative prewarm only and retains runtime when post-compile headroom recovers")
    @MainActor
    func memoryWarningCooldownAndPostCompileRetentionPolicy() {
        let warnedAt = Date(timeIntervalSince1970: 1_800_000_000)
        let fiveSecondsLater = warnedAt.addingTimeInterval(5)
        let afterCooldown = warnedAt.addingTimeInterval(KeyboardLocalSTTRunner.reloadCooldownAfterMemoryWarning + 1)

        // Speculative background warm-up waits out the 20 s cooldown after a memory warning.
        #expect(KeyboardLocalSTTRunner.shouldSkipForMemoryWarningCooldown(
            lastMemoryWarningAt: warnedAt,
            now: fiveSecondsLater,
            isUserInitiated: false
        ) == true)
        #expect(KeyboardLocalSTTRunner.shouldSkipForMemoryWarningCooldown(
            lastMemoryWarningAt: warnedAt,
            now: afterCooldown,
            isUserInitiated: false
        ) == false)

        // Explicit user dictation / Retry bypasses the static cooldown and trusts live memory checks.
        #expect(KeyboardLocalSTTRunner.shouldSkipForMemoryWarningCooldown(
            lastMemoryWarningAt: warnedAt,
            now: fiveSecondsLater,
            isUserInitiated: true
        ) == false)
        #expect(KeyboardLocalSTTRunner.shouldSkipForMemoryWarningCooldown(
            lastMemoryWarningAt: nil,
            now: fiveSecondsLater,
            isUserInitiated: false
        ) == false)

        // Post-warning retention requires >= 48 MB free (24 MB WebView + 24 MB transcribe) within >= 131 MB limit.
        let mb: UInt64 = 1 << 20
        let recovered = CohereNanoModelStore.KeyboardMemorySnapshot(footprint: 90 * mb, available: 80 * mb, neural: 220 * mb)
        let stillTight = CohereNanoModelStore.KeyboardMemorySnapshot(footprint: 135 * mb, available: 40 * mb, neural: 220 * mb)
        let lowLimit = CohereNanoModelStore.KeyboardMemorySnapshot(footprint: 40 * mb, available: 60 * mb, neural: 0)
        #expect(KeyboardLocalSTTRunner.canRetainRuntimeAfterMemoryWarning(snapshot: recovered) == true)
        #expect(KeyboardLocalSTTRunner.canRetainRuntimeAfterMemoryWarning(snapshot: stillTight) == false)
        #expect(KeyboardLocalSTTRunner.canRetainRuntimeAfterMemoryWarning(snapshot: lowLimit) == false)
    }

    @Test("Cohere Nano never falls back to Apple Speech when model is not installed")
    @MainActor
    func cohereNanoNeverFallsBackToAppleSpeechWhenMissing() async throws {
        // Skip only if a real Cohere Nano bundle happens to be installed in this test container.
        guard CohereNanoModelStore.installed() == nil else { return }

        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("cleardictation-nofallback-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let wav = dir.appendingPathComponent("speech.wav")
        let writer = try AudioWAVWriter(url: wav, sampleRate: 16_000)
        var samples = Data(count: 16_000 * 2)
        samples.withUnsafeMutableBytes { raw in
            let ptr = raw.bindMemory(to: Int16.self)
            for i in 0..<16_000 {
                ptr[i] = Int16(sin(Double(i) * 0.15) * 12_000)
            }
        }
        writer.append(pcm16Data: samples)
        _ = writer.finish()

        var cfg = DictationConfig.default
        cfg.transcriptionEngine = .cohereNano
        cfg.provider = .off

        do {
            _ = try await KeyboardLocalSTTRunner.shared.transcribeWithEngine(wavURL: wav, config: cfg)
            Issue.record("Expected CohereNanoRuntimeError.modelNotInstalled, not an Apple Speech fallback")
        } catch let error as CohereNanoRuntimeError {
            #expect(error == .modelNotInstalled)
        }

        do {
            _ = try await DictationPipeline().run(wavURL: wav, config: cfg)
            Issue.record("Expected DictationPipeline to throw CohereNanoRuntimeError.modelNotInstalled, not fall back to Apple Speech")
        } catch let error as CohereNanoRuntimeError {
            #expect(error == .modelNotInstalled)
        }
    }

    @Test("Tearing down an older KeyboardViewModel never drops warmup completion for a newer active observer")
    @MainActor
    func multiObserverWarmupSurvivesViewControllerTeardown() async {
        let cleanupRunner = KeyboardLocalCleanupWarmupRunner()
        var observed2: [Bool] = []

        let id1 = cleanupRunner.addObserver { _ in }
        let id2 = cleanupRunner.addObserver { state in
            observed2.append(state.isLoading)
        }
        defer { cleanupRunner.removeObserver(id2) }

        cleanupRunner.startIfNeeded {
            try? await Task.sleep(for: .milliseconds(40))
        }
        #expect(cleanupRunner.isWarmingUp == true)

        // Simulate VC #1 deallocating mid-compile: removing observer 1 must not clobber observer 2.
        cleanupRunner.removeObserver(id1)

        await waitUntilIdle(cleanupRunner)

        #expect(cleanupRunner.isWarmingUp == false)
        #expect(observed2 == [true, false])
    }

    @MainActor
    private func waitUntilIdle(
        _ runner: KeyboardLocalCleanupWarmupRunner,
        timeout: Duration = .seconds(10)
    ) async {
        guard runner.isWarmingUp else { return }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            MainActor.assumeIsolated {
                var resumed = false
                var observerID: UUID?
                var timeoutTask: Task<Void, Never>?

                @MainActor
                func finish() {
                    guard !resumed else { return }
                    resumed = true
                    if let id = observerID {
                        runner.removeObserver(id)
                        observerID = nil
                    }
                    timeoutTask?.cancel()
                    timeoutTask = nil
                    continuation.resume()
                }

                observerID = runner.addObserver { state in
                    if !state.isLoading {
                        finish()
                    }
                }
                if !runner.isWarmingUp {
                    finish()
                    return
                }
                timeoutTask = Task { @MainActor in
                    try? await Task.sleep(for: timeout)
                    finish()
                }
            }
        }
    }

    @Test("KeyboardLocalCleanupWarmupRunner retries transient lowMemoryHeadroom before succeeding")
    @MainActor
    func cleanupWarmupRunnerRetriesLowMemoryHeadroom() async {
        let runner = KeyboardLocalCleanupWarmupRunner()
        final class Counter: @unchecked Sendable {
            var attempts = 0
        }
        let counter = Counter()

        await runner.runAndAwait(
            followedSpeechWarmup: true,
            settleDelay: .zero,
            retryDelay: .milliseconds(5),
            maxHeadroomRetries: 4
        ) {
            counter.attempts += 1
            if counter.attempts < 3 {
                throw LocalCleanupRuntimeError.lowMemoryHeadroom
            }
        }

        #expect(counter.attempts == 3)
        #expect(runner.isWarmingUp == false)
    }

    @MainActor
    private func waitUntilIdle(
        _ coordinator: KeyboardWarmupSequenceCoordinator,
        timeout: Duration = .seconds(10)
    ) async {
        guard coordinator.isActive else { return }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            MainActor.assumeIsolated {
                var resumed = false
                var observerID: UUID?
                var timeoutTask: Task<Void, Never>?

                @MainActor
                func finish() {
                    guard !resumed else { return }
                    resumed = true
                    if let id = observerID {
                        coordinator.removeObserver(id)
                        observerID = nil
                    }
                    timeoutTask?.cancel()
                    timeoutTask = nil
                    continuation.resume()
                }

                observerID = coordinator.addObserver { phase in
                    if phase == .idle {
                        finish()
                    }
                }
                if !coordinator.isActive {
                    finish()
                    return
                }
                timeoutTask = Task { @MainActor in
                    try? await Task.sleep(for: timeout)
                    finish()
                }
            }
        }
    }

    @Test("KeyboardWarmupSequenceCoordinator runs 2-stage warmup atomically with zero idle gap and survives observer teardown")
    @MainActor
    func warmupSequenceCoordinatorAtomicTwoStageFlow() async {
        let coordinator = KeyboardWarmupSequenceCoordinator()
        var recordedPhases: [String] = []
        var sharedInProgressHistory: [Bool] = []
        var speechReleaseArg: Bool?
        var cleanupFollowedArg: Bool?

        let vc1Observer = coordinator.addObserver { _ in }
        let vc2Observer = coordinator.addObserver { phase in
            switch phase {
            case .idle:
                recordedPhases.append("idle")
            case .speech(_, let includesCleanup):
                recordedPhases.append("speech(both:\(includesCleanup))")
            case .cleanup(_, let followedSpeech):
                recordedPhases.append("cleanup(followed:\(followedSpeech))")
            case .completed(let includesBoth, let finalStage, _):
                recordedPhases.append("completed(both:\(includesBoth),final:\(finalStage == .cleanup ? "cleanup" : "speech"))")
            }
        }
        defer { coordinator.removeObserver(vc2Observer) }

        coordinator.startIfNeeded(
            needsSpeech: true,
            needsCleanup: true,
            twoStageCompletionBeat: .milliseconds(10),
            singleStageCompletionBeat: .milliseconds(10),
            onWarmupInProgressChanged: { active in
                sharedInProgressHistory.append(active)
            },
            speechWork: { releaseAfter in
                speechReleaseArg = releaseAfter
                // Simulate VC #1 deallocating mid-Stage-1; VC #2 must still receive Stage 2 -> completed -> idle.
                coordinator.removeObserver(vc1Observer)
                await Task.yield()
                return true
            },
            cleanupWork: { followedSpeech in
                cleanupFollowedArg = followedSpeech
                await Task.yield()
                return true
            }
        )

        #expect(coordinator.isActive == true)

        await waitUntilIdle(coordinator)

        #expect(coordinator.isActive == false)
        #expect(coordinator.didCompleteSequenceInProcess == true)
        #expect(speechReleaseArg == true)
        #expect(cleanupFollowedArg == true)
        #expect(recordedPhases == [
            "speech(both:true)",
            "cleanup(followed:true)",
            "completed(both:true,final:cleanup)",
            "idle",
        ])
        // Shared in-progress flag stayed true through both stages and cleared only at the very end.
        #expect(sharedInProgressHistory == [true, true, false])
    }

    @Test("KeyboardWarmupSequenceCoordinator never reports Ready or enters Stage 2 when Stage 1 fails or keyboard dismisses")
    @MainActor
    func warmupSequenceCoordinatorAbortsOnFailureOrDismissal() async {
        func label(_ phase: KeyboardWarmupSequenceCoordinator.Phase) -> String {
            switch phase {
            case .idle: "idle"
            case .speech(_, let both): "speech(both:\(both))"
            case .cleanup(_, let followed): "cleanup(followed:\(followed))"
            case .completed: "completed"
            }
        }

        // 1. Stage 1 failure skips Stage 2 and never emits .completed.
        do {
            let coordinator = KeyboardWarmupSequenceCoordinator()
            var phases: [String] = []
            var inProgress: [Bool] = []
            var cleanupCalls = 0
            let obs = coordinator.addObserver { phases.append(label($0)) }
            defer { coordinator.removeObserver(obs) }

            coordinator.startIfNeeded(
                needsSpeech: true,
                needsCleanup: true,
                twoStageCompletionBeat: .milliseconds(10),
                singleStageCompletionBeat: .milliseconds(10),
                onWarmupInProgressChanged: { inProgress.append($0) },
                speechWork: { _ in false },
                cleanupWork: { _ in
                    cleanupCalls += 1
                    return true
                }
            )
            await waitUntilIdle(coordinator)
            #expect(cleanupCalls == 0)
            #expect(coordinator.didCompleteSequenceInProcess == false)
            #expect(phases == ["speech(both:true)", "idle"])
            #expect(inProgress == [true, false])
        }

        // 2. Stage 2 failure exits straight to .idle without .completed.
        do {
            let coordinator = KeyboardWarmupSequenceCoordinator()
            var phases: [String] = []
            let obs = coordinator.addObserver { phases.append(label($0)) }
            defer { coordinator.removeObserver(obs) }

            coordinator.startIfNeeded(
                needsSpeech: true,
                needsCleanup: true,
                twoStageCompletionBeat: .milliseconds(10),
                singleStageCompletionBeat: .milliseconds(10),
                onWarmupInProgressChanged: { _ in },
                speechWork: { _ in true },
                cleanupWork: { _ in false }
            )
            await waitUntilIdle(coordinator)
            #expect(coordinator.didCompleteSequenceInProcess == false)
            #expect(phases == ["speech(both:true)", "cleanup(followed:true)", "idle"])
        }

        // 3. handleDisappear() during Stage 1 prevents Stage 2 from ever starting.
        do {
            let coordinator = KeyboardWarmupSequenceCoordinator()
            var phases: [String] = []
            var cleanupCalls = 0
            let obs = coordinator.addObserver { phases.append(label($0)) }
            defer { coordinator.removeObserver(obs) }

            coordinator.startIfNeeded(
                needsSpeech: true,
                needsCleanup: true,
                twoStageCompletionBeat: .milliseconds(10),
                singleStageCompletionBeat: .milliseconds(10),
                onWarmupInProgressChanged: { _ in },
                speechWork: { _ in
                    coordinator.handleDisappear()
                    await Task.yield()
                    return true
                },
                cleanupWork: { _ in
                    cleanupCalls += 1
                    return true
                }
            )
            await waitUntilIdle(coordinator)
            #expect(cleanupCalls == 0)
            #expect(coordinator.didCompleteSequenceInProcess == false)
            #expect(phases == ["speech(both:true)", "idle"])
        }
    }

    @Test("KeyboardLocalCleanupWarmupRunner stops retrying and returns false after handleDisappear")
    @MainActor
    func cleanupWarmupRunnerAbortsRetryOnDisappear() async {
        let runner = KeyboardLocalCleanupWarmupRunner()
        final class Counter: @unchecked Sendable {
            var attempts = 0
        }
        let counter = Counter()

        let succeeded = await runner.runAndAwait(
            followedSpeechWarmup: true,
            settleDelay: .zero,
            retryDelay: .milliseconds(200),
            maxHeadroomRetries: 4
        ) {
            counter.attempts += 1
            await MainActor.run {
                runner.handleDisappear()
            }
            throw LocalCleanupRuntimeError.lowMemoryHeadroom
        }
        #expect(succeeded == false)
        #expect(counter.attempts == 1)
        #expect(runner.isWarmingUp == false)
    }

    @Test("Speculative warm Cohere reload skips at 58-71 MiB when Clear Local is resident, while cold warmup and user-initiated loads proceed and reclaim idle Clear Local")
    @MainActor
    func coResidencySpeculativeSkipVsUserReclamationAndCooldown() {
        let midMem = CohereNanoModelStore.KeyboardMemorySnapshot(
            footprint: 90 << 20,
            available: 65 << 20,
            neural: 1835 << 20
        )
        let tightMem = CohereNanoModelStore.KeyboardMemorySnapshot(
            footprint: 95 << 20,
            available: 50 << 20,
            neural: 1835 << 20
        )
        let ampleMem = CohereNanoModelStore.KeyboardMemorySnapshot(
            footprint: 90 << 20,
            available: 86 << 20,
            neural: 1835 << 20
        )
        let lowLimitMem = CohereNanoModelStore.KeyboardMemorySnapshot(
            footprint: 60 << 20,
            available: 50 << 20,
            neural: 1835 << 20
        )
        let idlePeer = OnDeviceModelCoordinator.PeerStatus(resident: true, allIdle: true)
        let busyPeer = OnDeviceModelCoordinator.PeerStatus(resident: true, allIdle: false)
        let noPeer = OnDeviceModelCoordinator.PeerStatus(resident: false, allIdle: true)

        // 1. Warm speculative reload at 65 MiB free while Clear Local is resident MUST skip.
        #expect(KeyboardLocalSTTRunner.shouldSkipSpeculativeWarmLoadForCoResidency(
            isUserInitiated: false,
            isColdCompile: false,
            peerResident: true,
            snapshot: midMem
        ) == true)

        // 2. Ample headroom (>= 72 MiB), cold warmup (Twin Dials), user-initiated loads, or no peer do NOT skip.
        #expect(KeyboardLocalSTTRunner.shouldSkipSpeculativeWarmLoadForCoResidency(
            isUserInitiated: false,
            isColdCompile: false,
            peerResident: true,
            snapshot: ampleMem
        ) == false)
        #expect(KeyboardLocalSTTRunner.shouldSkipSpeculativeWarmLoadForCoResidency(
            isUserInitiated: false,
            isColdCompile: true,
            peerResident: true,
            snapshot: midMem
        ) == false)
        #expect(KeyboardLocalSTTRunner.shouldSkipSpeculativeWarmLoadForCoResidency(
            isUserInitiated: true,
            isColdCompile: false,
            peerResident: true,
            snapshot: midMem
        ) == false)
        #expect(KeyboardLocalSTTRunner.shouldSkipSpeculativeWarmLoadForCoResidency(
            isUserInitiated: false,
            isColdCompile: false,
            peerResident: false,
            snapshot: midMem
        ) == false)

        // 3. User-initiated recording/Retry at 50 MiB free (below 58 MiB floor) CAN reclaim idle Clear Local,
        //    whereas at 65 MiB free (58-71 MiB band) Cohere already meets its load floor and MUST NOT evict Clear Local.
        #expect(KeyboardLocalSTTRunner.canReclaimIdlePeerBeforeLoad(
            isUserInitiated: true,
            isColdCompile: false,
            peerStatus: idlePeer,
            snapshot: tightMem
        ) == true)
        #expect(KeyboardLocalSTTRunner.canReclaimIdlePeerBeforeLoad(
            isUserInitiated: true,
            isColdCompile: false,
            peerStatus: idlePeer,
            snapshot: midMem
        ) == false)
        // Cold warmup (Twin Dials) still reclaims idle Clear Local below 72 MiB.
        #expect(KeyboardLocalSTTRunner.canReclaimIdlePeerBeforeLoad(
            isUserInitiated: false,
            isColdCompile: true,
            peerStatus: idlePeer,
            snapshot: midMem
        ) == true)
        // Healthy co-residency (>= 72 MiB) must NOT evict Clear Local.
        #expect(KeyboardLocalSTTRunner.canReclaimIdlePeerBeforeLoad(
            isUserInitiated: true,
            isColdCompile: false,
            peerStatus: idlePeer,
            snapshot: ampleMem
        ) == false)
        // Busy peer, no peer, low process limit (< 131 MiB), or warm speculative load cannot reclaim.
        #expect(KeyboardLocalSTTRunner.canReclaimIdlePeerBeforeLoad(
            isUserInitiated: true,
            isColdCompile: false,
            peerStatus: busyPeer,
            snapshot: tightMem
        ) == false)
        #expect(KeyboardLocalSTTRunner.canReclaimIdlePeerBeforeLoad(
            isUserInitiated: true,
            isColdCompile: false,
            peerStatus: noPeer,
            snapshot: tightMem
        ) == false)
        #expect(KeyboardLocalSTTRunner.canReclaimIdlePeerBeforeLoad(
            isUserInitiated: true,
            isColdCompile: false,
            peerStatus: idlePeer,
            snapshot: lowLimitMem
        ) == false)
        #expect(KeyboardLocalSTTRunner.canReclaimIdlePeerBeforeLoad(
            isUserInitiated: false,
            isColdCompile: false,
            peerStatus: idlePeer,
            snapshot: tightMem
        ) == false)

        // 4. Inconclusive cooldown throttles warm speculative retries but never blocks user-initiated or cold loads.
        let failedAt = Date(timeIntervalSince1970: 2_000)
        let during = failedAt.addingTimeInterval(5)
        let after = failedAt.addingTimeInterval(KeyboardLocalSTTRunner.reloadCooldownAfterInconclusive + 1)
        #expect(KeyboardLocalSTTRunner.shouldSkipForInconclusiveCooldown(
            lastInconclusiveAt: failedAt,
            now: during,
            isUserInitiated: false,
            isColdCompile: false
        ) == true)
        #expect(KeyboardLocalSTTRunner.shouldSkipForInconclusiveCooldown(
            lastInconclusiveAt: failedAt,
            now: during,
            isUserInitiated: true,
            isColdCompile: false
        ) == false)
        #expect(KeyboardLocalSTTRunner.shouldSkipForInconclusiveCooldown(
            lastInconclusiveAt: failedAt,
            now: during,
            isUserInitiated: false,
            isColdCompile: true
        ) == false)
        #expect(KeyboardLocalSTTRunner.shouldSkipForInconclusiveCooldown(
            lastInconclusiveAt: failedAt,
            now: after,
            isUserInitiated: false,
            isColdCompile: false
        ) == false)
    }

    @Test("KeyboardLocalCleanupWarmupRunner retries transient verificationInconclusive up to 2 times and aborts cleanly on disappear")
    @MainActor
    func clearLocalWarmupRetriesInconclusiveBoundedAndRespectsDisappear() async {
        final class Counter: @unchecked Sendable {
            var attempts = 0
        }

        // 1. Succeeds on attempt 3 after 2 transient verificationInconclusive failures.
        let runner1 = KeyboardLocalCleanupWarmupRunner()
        let c1 = Counter()
        let ok = await runner1.runAndAwait(
            followedSpeechWarmup: true,
            settleDelay: .zero,
            retryDelay: .zero,
            maxHeadroomRetries: 5
        ) {
            c1.attempts += 1
            if c1.attempts < 3 {
                throw LocalCleanupRuntimeError.verificationInconclusive
            }
        }
        #expect(ok == true)
        #expect(c1.attempts == 3)

        // 2. Stops after 2 inconclusive retries (3 total attempts) instead of spinning forever.
        let runner2 = KeyboardLocalCleanupWarmupRunner()
        let c2 = Counter()
        let failed = await runner2.runAndAwait(
            followedSpeechWarmup: true,
            settleDelay: .zero,
            retryDelay: .zero,
            maxHeadroomRetries: 8
        ) {
            c2.attempts += 1
            throw LocalCleanupRuntimeError.verificationInconclusive
        }
        #expect(failed == false)
        #expect(c2.attempts == 3)

        // 3. Aborts immediately if handleDisappear fires during an inconclusive retry.
        let runner3 = KeyboardLocalCleanupWarmupRunner()
        let c3 = Counter()
        let dismissed = await runner3.runAndAwait(
            followedSpeechWarmup: true,
            settleDelay: .zero,
            retryDelay: .milliseconds(50),
            maxHeadroomRetries: 5
        ) {
            c3.attempts += 1
            await MainActor.run { runner3.handleDisappear() }
            throw LocalCleanupRuntimeError.verificationInconclusive
        }
        #expect(dismissed == false)
        #expect(c3.attempts == 1)
    }

    @Test("KeyboardLocalCleanupWarmupRunner caps prefillUnavailable retries at 1 instead of exhausting headroom retries")
    @MainActor
    func clearLocalWarmupCapsPrefillUnavailableRetries() async {
        final class Counter: @unchecked Sendable {
            var attempts = 0
        }

        // 1. Transient prefillUnavailable recovers on attempt 2.
        let runner1 = KeyboardLocalCleanupWarmupRunner()
        let c1 = Counter()
        let ok = await runner1.runAndAwait(
            followedSpeechWarmup: true,
            settleDelay: .zero,
            retryDelay: .zero,
            maxHeadroomRetries: 10
        ) {
            c1.attempts += 1
            if c1.attempts == 1 {
                throw LocalCleanupRuntimeError.prefillUnavailable
            }
        }
        #expect(ok == true)
        #expect(c1.attempts == 2)

        // 2. Persistent prefillUnavailable stops after 1 retry (2 total attempts), never running 11 attempts.
        let runner2 = KeyboardLocalCleanupWarmupRunner()
        let c2 = Counter()
        let failed = await runner2.runAndAwait(
            followedSpeechWarmup: true,
            settleDelay: .zero,
            retryDelay: .zero,
            maxHeadroomRetries: 10
        ) {
            c2.attempts += 1
            throw LocalCleanupRuntimeError.prefillUnavailable
        }
        #expect(failed == false)
        #expect(c2.attempts == 2)

        // 3. compileLeaseBusy ends warmup immediately after its single wait without headroom retries.
        let runner3 = KeyboardLocalCleanupWarmupRunner()
        let c3 = Counter()
        let leaseBusy = await runner3.runAndAwait(
            followedSpeechWarmup: true,
            settleDelay: .zero,
            retryDelay: .zero,
            maxHeadroomRetries: 10
        ) {
            c3.attempts += 1
            throw LocalCleanupRuntimeError.compileLeaseBusy
        }
        #expect(leaseBusy == false)
        #expect(c3.attempts == 1)
    }

    @Test("Transient handleDisappear followed by handleAppear during Stage 1 or Stage 2 still runs Clear Local setup to completion")
    @MainActor
    func transientDisappearThenAppearCompletesBothStagesAndRetries() async {
        func label(_ phase: KeyboardWarmupSequenceCoordinator.Phase) -> String {
            switch phase {
            case .idle: "idle"
            case .speech(_, let both): "speech(both:\(both))"
            case .cleanup(_, let followed): "cleanup(followed:\(followed))"
            case .completed(let both, let final, _):
                "completed(both:\(both),final:\(final == .cleanup ? "cleanup" : "speech"))"
            }
        }

        // 1. Transient disappear -> reappear during Stage 1 MUST NOT skip Stage 2 (Clear Local).
        do {
            let coordinator = KeyboardWarmupSequenceCoordinator()
            var phases: [String] = []
            var cleanupCalls = 0
            let obs = coordinator.addObserver { phases.append(label($0)) }
            defer { coordinator.removeObserver(obs) }

            coordinator.startIfNeeded(
                needsSpeech: true,
                needsCleanup: true,
                twoStageCompletionBeat: .milliseconds(10),
                singleStageCompletionBeat: .milliseconds(10),
                onWarmupInProgressChanged: { _ in },
                speechWork: { _ in
                    coordinator.handleDisappear()
                    await Task.yield()
                    coordinator.handleAppear()
                    await Task.yield()
                    return true
                },
                cleanupWork: { followedSpeech in
                    #expect(followedSpeech == true)
                    cleanupCalls += 1
                    coordinator.handleDisappear()
                    await Task.yield()
                    coordinator.handleAppear()
                    await Task.yield()
                    return true
                }
            )
            await waitUntilIdle(coordinator)
            #expect(cleanupCalls == 1)
            #expect(coordinator.didCompleteSequenceInProcess == true)
            #expect(phases == [
                "speech(both:true)",
                "cleanup(followed:true)",
                "completed(both:true,final:cleanup)",
                "idle",
            ])
        }

        // 2. Transient disappear -> reappear during a Stage 2 headroom retry MUST continue retrying and succeed.
        do {
            let runner = KeyboardLocalCleanupWarmupRunner()
            final class Counter: @unchecked Sendable {
                var attempts = 0
            }
            let counter = Counter()
            let succeeded = await runner.runAndAwait(
                followedSpeechWarmup: true,
                settleDelay: .zero,
                retryDelay: .milliseconds(10),
                maxHeadroomRetries: 4
            ) {
                counter.attempts += 1
                if counter.attempts == 1 {
                    await MainActor.run {
                        runner.handleDisappear()
                        runner.handleAppear()
                    }
                    throw LocalCleanupRuntimeError.lowMemoryHeadroom
                }
            }
            #expect(succeeded == true)
            #expect(counter.attempts == 2)
            #expect(runner.isWarmingUp == false)
        }
    }
}

@testable import ClearDictationKit
import Foundation
import os
import Testing
import UIKit
@testable import ClearDictation

struct CompanionPronunciationWarmupTests {
    private final class Harness: @unchecked Sendable {
        var isAppRuntimeWarmed = false
        var isCohereInstalled = true
        var isCohereDownloadBusy = false
        var isLocalCleanupDownloadBusy = false
        var isKeyboardWarmupInProgress = false
        var isKeyboardPrefillWarmupInProgress = false
        var activeCompileLeaseOwner: OnDeviceANECompileLease.Owner?
        var isKeyboardSpeechWarmupRecorded = true
        var needsKeyboardLocalCleanupWarmup = false
        var now = Date(timeIntervalSince1970: 1_700_000_000)

        private let recordedPrewarmPriorities = OSAllocatedUnfairLock<[TaskPriority]>(initialState: [])
        private let recordedEvictCount = OSAllocatedUnfairLock<Int>(initialState: 0)
        private let recordedDownloadBusyChecks = OSAllocatedUnfairLock<Int>(initialState: 0)

        var prewarmPriorities: [TaskPriority] {
            recordedPrewarmPriorities.withLock { $0 }
        }
        var evictCount: Int {
            recordedEvictCount.withLock { $0 }
        }
        var downloadBusyCheckCount: Int {
            recordedDownloadBusyChecks.withLock { $0 }
        }

        var clearCompanionFlagCount = 0
        var clearMarkerCount = 0
        var beganBackgroundTasks: [(name: String, id: UIBackgroundTaskIdentifier, expire: @MainActor @Sendable () -> Void)] = []
        var endedBackgroundTaskIDs: [UIBackgroundTaskIdentifier] = []
        private var nextTaskID = 100

        @MainActor
        func makeDependencies(
            pollInterval: Duration = .milliseconds(10),
            maxPolls: Int = 50
        ) -> CompanionPronunciationWarmup.Dependencies {
            CompanionPronunciationWarmup.Dependencies(
                isAppRuntimeWarmed: { [self] in self.isAppRuntimeWarmed },
                isCohereInstalled: { [self] in self.isCohereInstalled },
                isCohereDownloadBusy: { [self] in self.isCohereDownloadBusy },
                isLocalCleanupDownloadBusy: { [self] in
                    self.recordedDownloadBusyChecks.withLock { $0 += 1 }
                    return self.isLocalCleanupDownloadBusy
                },
                isKeyboardWarmupInProgress: { [self] in self.isKeyboardWarmupInProgress },
                isKeyboardPrefillWarmupInProgress: { [self] in self.isKeyboardPrefillWarmupInProgress },
                activeCompileLeaseOwner: { [self] in self.activeCompileLeaseOwner },
                isKeyboardSpeechWarmupRecorded: { [self] in self.isKeyboardSpeechWarmupRecorded },
                needsKeyboardLocalCleanupWarmup: { [self] in self.needsKeyboardLocalCleanupWarmup },
                prewarmAction: { [self] priority in
                    self.recordedPrewarmPriorities.withLock { $0.append(priority) }
                },
                evictAction: { [self] in
                    self.recordedEvictCount.withLock { $0 += 1 }
                },
                clearCompanionWarmupInProgress: { [self] in
                    self.clearCompanionFlagCount += 1
                },
                clearWarmedMarker: { [self] in
                    self.clearMarkerCount += 1
                },
                beginBackgroundTask: { [self] name, expire in
                    let id = UIBackgroundTaskIdentifier(rawValue: self.nextTaskID)
                    self.nextTaskID += 1
                    self.beganBackgroundTasks.append((name, id, expire))
                    return id
                },
                endBackgroundTask: { [self] id in
                    self.endedBackgroundTaskIDs.append(id)
                },
                now: { [self] in self.now },
                deferPollInterval: pollInterval,
                maxDeferPolls: maxPolls
            )
        }
    }

    @MainActor
    private func waitUntil(
        timeout: Duration = .seconds(10),
        condition: @MainActor () -> Bool
    ) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while !condition() {
            if ContinuousClock.now >= deadline { return false }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return true
    }

    @Test("App-launch prewarm defers while keyboard background prefill is active and runs once it clears")
    @MainActor
    func appLaunchDefersDuringKeyboardPrefillThenRuns() async {
        let harness = Harness()
        harness.isKeyboardPrefillWarmupInProgress = true
        let warmup = CompanionPronunciationWarmup(dependencies: harness.makeDependencies())

        warmup.prewarmOnAppLaunchIfNeeded()
        #expect(warmup.isDeferringPrewarmForTesting == true)
        try? await Task.sleep(for: .milliseconds(35))
        #expect(harness.prewarmPriorities.isEmpty)

        harness.isKeyboardPrefillWarmupInProgress = false
        let started = await waitUntil { harness.prewarmPriorities.count == 1 }
        #expect(started == true)
        #expect(harness.prewarmPriorities == [.utility])
        #expect(warmup.isDeferringPrewarmForTesting == false)
    }

    @Test("Dictionary cold prewarm defers during Clear Cleanup download or keyboard prefill and upgrades deferred launch wait")
    @MainActor
    func dictionaryColdPrewarmDefersAndUpgradesPriority() async {
        let harness = Harness()
        harness.isLocalCleanupDownloadBusy = true
        let warmup = CompanionPronunciationWarmup(dependencies: harness.makeDependencies())

        warmup.prewarmOnAppLaunchIfNeeded()
        #expect(warmup.isDeferringPrewarmForTesting == true)

        // Opening Dictionary while contended upgrades the pending deferred trigger to userInitiated.
        warmup.prewarmForDictionary()
        try? await Task.sleep(for: .milliseconds(35))
        #expect(harness.prewarmPriorities.isEmpty)

        harness.isLocalCleanupDownloadBusy = false
        let started = await waitUntil { harness.prewarmPriorities.count == 1 }
        #expect(started == true)
        #expect(harness.prewarmPriorities == [.userInitiated])
    }

    @Test("Dictionary warm reload runs immediately even while keyboard prefill or Clear Cleanup download is active")
    @MainActor
    func dictionaryWarmReloadDoesNotDefer() async {
        let harness = Harness()
        harness.isAppRuntimeWarmed = true
        harness.isKeyboardPrefillWarmupInProgress = true
        harness.isLocalCleanupDownloadBusy = true
        let warmup = CompanionPronunciationWarmup(dependencies: harness.makeDependencies())

        warmup.prewarmForDictionary()
        let started = await waitUntil { harness.prewarmPriorities.count == 1 }
        #expect(started == true)
        #expect(harness.prewarmPriorities == [.userInitiated])
        #expect(warmup.isDeferringPrewarmForTesting == false)
    }

    @Test("Elapsed active warmup timer excludes backgrounded and suspended intervals")
    @MainActor
    func elapsedActiveSecondsExcludesBackgroundTime() {
        let harness = Harness()
        let warmup = CompanionPronunciationWarmup(dependencies: harness.makeDependencies())

        warmup.updateLoadingState(isLoading: true, isCold: true)
        #expect(warmup.elapsedActiveSeconds(at: harness.now) == 0)

        // 7 seconds in foreground.
        harness.now = harness.now.addingTimeInterval(7)
        #expect(warmup.elapsedActiveSeconds(at: harness.now) == 7)

        // App moves to background for 45 seconds (e.g. testing keyboard in Messages).
        warmup.handleAppBackgrounded()
        harness.now = harness.now.addingTimeInterval(45)
        #expect(warmup.elapsedActiveSeconds(at: harness.now) == 7)

        // App returns to foreground and runs 4 more seconds -> total active is 11s, not 56s.
        warmup.handleAppBecameActive()
        harness.now = harness.now.addingTimeInterval(4)
        #expect(warmup.elapsedActiveSeconds(at: harness.now) == 11)

        // Finishing clears timer state cleanly.
        warmup.updateLoadingState(isLoading: false, isCold: false)
        #expect(warmup.isWarmingUp == false)
        #expect(warmup.isColdCompiling == false)
        #expect(warmup.warmupStartedAt == nil)
        #expect(warmup.elapsedActiveSeconds(at: harness.now) == 0)
    }

    @Test("Cold warmup acquires a background task assertion and ends it once on completion or expiration")
    @MainActor
    func coldWarmupBackgroundTaskLifecycle() {
        let harness = Harness()
        let warmup = CompanionPronunciationWarmup(dependencies: harness.makeDependencies())

        // Warm reload does not request a background task.
        warmup.updateLoadingState(isLoading: true, isCold: false)
        #expect(harness.beganBackgroundTasks.isEmpty)
        warmup.updateLoadingState(isLoading: false, isCold: false)

        // Cold compile requests one background task and ends it on completion.
        warmup.updateLoadingState(isLoading: true, isCold: true)
        #expect(harness.beganBackgroundTasks.count == 1)
        let firstID = harness.beganBackgroundTasks[0].id
        warmup.updateLoadingState(isLoading: false, isCold: false)
        #expect(harness.endedBackgroundTaskIDs == [firstID])

        // Expiration handler ends the task immediately and subsequent finish does not double-end.
        warmup.updateLoadingState(isLoading: true, isCold: true)
        #expect(harness.beganBackgroundTasks.count == 2)
        let second = harness.beganBackgroundTasks[1]
        second.expire()
        #expect(harness.endedBackgroundTaskIDs == [firstID, second.id])
        warmup.updateLoadingState(isLoading: false, isCold: false)
        #expect(harness.endedBackgroundTaskIDs == [firstID, second.id])
    }

    @Test("Reset cancels deferred prewarm, ends background work, and clears shared companion flag")
    @MainActor
    func resetCleansUpAllState() async {
        let harness = Harness()
        harness.isKeyboardPrefillWarmupInProgress = true
        let warmup = CompanionPronunciationWarmup(dependencies: harness.makeDependencies())

        warmup.prewarmForDictionary()
        #expect(warmup.isDeferringPrewarmForTesting == true)
        warmup.updateLoadingState(isLoading: true, isCold: true)
        #expect(warmup.isDeferringPrewarmForTesting == false)
        #expect(harness.beganBackgroundTasks.count == 1)

        warmup.reset()
        #expect(warmup.isWarmingUp == false)
        #expect(warmup.isColdCompiling == false)
        #expect(warmup.warmupStartedAt == nil)
        #expect(harness.clearCompanionFlagCount == 1)
        #expect(harness.clearMarkerCount == 1)
        #expect(harness.endedBackgroundTaskIDs == [harness.beganBackgroundTasks[0].id])
        let evicted = await waitUntil { harness.evictCount == 1 }
        #expect(evicted == true)
    }

    @Test("Deferred Dictionary prewarm survives active Cohere download and background/foreground round-trip")
    @MainActor
    func deferredDictionaryPrewarmSurvivesDownloadAndBackgrounding() async {
        let harness = Harness()
        harness.isCohereInstalled = false
        harness.isCohereDownloadBusy = true
        harness.isKeyboardSpeechWarmupRecorded = false
        let warmup = CompanionPronunciationWarmup(dependencies: harness.makeDependencies())

        // Opening Dictionary while Clear Speech is still downloading preserves a pending Dictionary request.
        warmup.prewarmForDictionary()
        #expect(warmup.isDeferringPrewarmForTesting == true)
        #expect(warmup.hasPendingDeferredTriggerForTesting == true)

        // Backgrounding pauses polling without discarding the pending Dictionary trigger.
        warmup.handleAppBackgrounded()
        #expect(warmup.isDeferringPrewarmForTesting == false)
        #expect(warmup.hasPendingDeferredTriggerForTesting == true)

        // Clear Speech finishes downloading while backgrounded; returning to active resumes and prewarms.
        harness.isCohereDownloadBusy = false
        harness.isCohereInstalled = true
        warmup.handleAppBecameActive(resumePendingPrewarm: true)

        let started = await waitUntil { harness.prewarmPriorities.count == 1 }
        #expect(started == true)
        #expect(harness.prewarmPriorities == [.userInitiated])
        #expect(warmup.hasPendingDeferredTriggerForTesting == false)
    }

    @Test("App-launch prewarm waits through active Twin Dials setup and starts once keyboard markers record")
    @MainActor
    func appLaunchDefersThroughActiveKeyboardSetupThenStarts() async {
        let harness = Harness()
        harness.isKeyboardSpeechWarmupRecorded = false
        harness.isKeyboardWarmupInProgress = true
        let warmup = CompanionPronunciationWarmup(dependencies: harness.makeDependencies())

        warmup.prewarmOnAppLaunchIfNeeded()
        #expect(warmup.isDeferringPrewarmForTesting == true)
        try? await Task.sleep(for: .milliseconds(30))
        #expect(harness.prewarmPriorities.isEmpty)

        harness.isKeyboardSpeechWarmupRecorded = true
        harness.isKeyboardWarmupInProgress = false
        let started = await waitUntil { harness.prewarmPriorities.count == 1 }
        #expect(started == true)
        #expect(harness.prewarmPriorities == [.utility])
    }

    @Test("Long download exceeding maxDeferPolls does not strand pending foreground Dictionary prewarm")
    @MainActor
    func longDownloadExceedingMaxPollsStillResumesDictionaryPrewarm() async {
        let harness = Harness()
        harness.isLocalCleanupDownloadBusy = true
        // Use a small maxPolls (3) and wait deterministically for > 6 poll checks while busy.
        let warmup = CompanionPronunciationWarmup(
            dependencies: harness.makeDependencies(pollInterval: .milliseconds(5), maxPolls: 3)
        )

        warmup.prewarmForDictionary()
        #expect(warmup.isDeferringPrewarmForTesting == true)
        let polledPastCap = await waitUntil { harness.downloadBusyCheckCount >= 6 }
        #expect(polledPastCap == true)
        #expect(harness.prewarmPriorities.isEmpty)
        #expect(warmup.isDeferringPrewarmForTesting == true)

        // Download finally finishes while Dictionary is still open in foreground -> prewarm starts!
        harness.isLocalCleanupDownloadBusy = false
        let started = await waitUntil { harness.prewarmPriorities.count == 1 }
        #expect(started == true)
        #expect(harness.prewarmPriorities == [.userInitiated])
    }

    // MARK: - CompanionPronunciationRuntimeCache Concurrency & Lease Regression Tests (Off-MainActor)

    private struct FakeRuntime: Sendable, Equatable {
        let id: Int
    }

    private func makeDummyInstalled() -> CohereNanoModelStore.Installed {
        let base = URL(fileURLWithPath: "/tmp/cleardictation-fake-cohere")
        return CohereNanoModelStore.Installed(
            directory: base,
            encoder: base.appendingPathComponent("enc.mlmodelc"),
            decoder: base.appendingPathComponent("dec.mlmodelc"),
            embedTokens: base.appendingPathComponent("emb.bin"),
            embedScales: base.appendingPathComponent("scales.bin"),
            ropeCos: base.appendingPathComponent("cos.bin"),
            ropeSin: base.appendingPathComponent("sin.bin"),
            melFilters: base.appendingPathComponent("mel.bin"),
            tokenizer: base.appendingPathComponent("tok.json"),
            metadata: base.appendingPathComponent("meta.json"),
            licenses: base.appendingPathComponent("LICENSES.md")
        )
    }

    private func waitForWaiters(
        in cache: CompanionPronunciationRuntimeCache<FakeRuntime>,
        count: Int,
        timeout: Duration = .seconds(10)
    ) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while await cache.inFlightWaiterCountForTesting < count {
            if ContinuousClock.now >= deadline { return false }
            try? await Task.sleep(for: .milliseconds(1))
        }
        return true
    }

    @Test("Concurrent prewarm and transcription never wedge the loader across 50 trials")
    func concurrentPrewarmAndTranscriptionNeverWedge() async throws {
        let installed = makeDummyInstalled()
        for trial in 0..<50 {
            let loadCount = OSAllocatedUnfairLock<Int>(initialState: 0)
            let isLoadingBox = OSAllocatedUnfairLock<Bool>(initialState: false)
            let isLoadedBox = OSAllocatedUnfairLock<Bool>(initialState: false)
            let warmedBox = OSAllocatedUnfairLock<Bool>(initialState: false)
            let gate = AsyncStream<Void>.makeStream()
            let started = AsyncStream<Void>.makeStream()

            let cache = CompanionPronunciationRuntimeCache<FakeRuntime>(
                idleTTL: .seconds(60),
                resolveInstalled: { installed },
                isAppWarmed: { warmedBox.withLock { $0 } },
                markAppWarmed: { warmedBox.withLock { $0 = true } },
                acquireColdLease: { OnDeviceANECompileLease.Token(owner: .companionSpeech) },
                releaseColdLease: { _ in },
                setCompanionWarmupActive: { _ in },
                onLoadingStateChanged: { isLoading, _ in
                    isLoadingBox.withLock { $0 = isLoading }
                },
                onLoadedStateChanged: { loaded in
                    isLoadedBox.withLock { $0 = loaded }
                },
                loadRuntime: { _, _ in
                    let n = loadCount.withLock { count -> Int in
                        count += 1
                        return count
                    }
                    started.continuation.yield()
                    for await _ in gate.stream { break }
                    return FakeRuntime(id: trial * 10 + n)
                }
            )

            let prewarmTask = Task.detached {
                try await cache.prewarm()
            }
            for await _ in started.stream { break }

            // Second caller joins the in-flight load and transcribes (calling scheduleEviction()).
            let transcribeTask = Task.detached {
                try await cache.withLoadedRuntime { runtime in runtime.id }
            }
            let attached = await waitForWaiters(in: cache, count: 2)
            #expect(attached == true)

            // Release the shared load so both initiator and joined waiter race to resume.
            gate.continuation.yield()
            gate.continuation.finish()

            try await prewarmTask.value
            let heardID = try await transcribeTask.value

            #expect(heardID == trial * 10 + 1)
            #expect(loadCount.withLock { $0 } == 1)
            #expect(await cache.hasInFlightLoadForTesting == false)
            #expect(await cache.hasCachedRuntimeForTesting == true)
            #expect(isLoadingBox.withLock { $0 } == false)
            #expect(isLoadedBox.withLock { $0 } == true)
        }
    }

    @Test("Eviction invalidates both initiator and joined callers even if GCD finishes after cancellation across 40 trials")
    func evictionInvalidatesInitiatorAndJoinedWaitersAfterLateCompletion() async throws {
        let installed = makeDummyInstalled()
        let loadQueue = DispatchQueue(label: "test.cleardictation.lateGCD", attributes: .concurrent)

        for trial in 0..<40 {
            let loadCount = OSAllocatedUnfairLock<Int>(initialState: 0)
            let gate = DispatchSemaphore(value: 0)
            let enteredGCD = AsyncStream<Void>.makeStream()

            let cache = CompanionPronunciationRuntimeCache<FakeRuntime>(
                idleTTL: .seconds(60),
                resolveInstalled: { installed },
                isAppWarmed: { false },
                markAppWarmed: {},
                acquireColdLease: { OnDeviceANECompileLease.Token(owner: .companionSpeech) },
                releaseColdLease: { _ in },
                setCompanionWarmupActive: { _ in },
                onLoadingStateChanged: { _, _ in },
                onLoadedStateChanged: { _ in },
                loadRuntime: { _, _ in
                    let n = loadCount.withLock { count -> Int in
                        count += 1
                        return count
                    }
                    // First load simulates synchronous non-interruptible GCD compilation that finishes
                    // AFTER `evict()` has already cancelled the task.
                    if n == 1 {
                        return await withCheckedContinuation { continuation in
                            loadQueue.async {
                                enteredGCD.continuation.yield()
                                gate.wait()
                                continuation.resume(returning: FakeRuntime(id: trial * 100 + 1))
                            }
                        }
                    }
                    return FakeRuntime(id: trial * 100 + n)
                }
            )

            let initiator = Task.detached {
                try await cache.ensureLoaded()
            }
            for await _ in enteredGCD.stream { break }

            let joiner = Task.detached {
                try await cache.ensureLoaded()
            }
            let bothAttached = await waitForWaiters(in: cache, count: 2)
            #expect(bothAttached == true)

            await cache.evict()
            // Unblock GCD AFTER evict() so the underlying load still produces a FakeRuntime.
            gate.signal()

            let initiatorResult = await initiator.result
            let joinerResult = await joiner.result

            switch initiatorResult {
            case .success:
                Issue.record("Trial \(trial): initiator unexpectedly received evicted runtime")
            case .failure(let error):
                #expect(error is CancellationError)
            }
            switch joinerResult {
            case .success:
                Issue.record("Trial \(trial): joiner unexpectedly received evicted runtime")
            case .failure(let error):
                #expect(error is CancellationError)
            }

            #expect(await cache.hasInFlightLoadForTesting == false)
            #expect(await cache.hasCachedRuntimeForTesting == false)

            // Subsequent load succeeds cleanly with a fresh runtime.
            let fresh = try await cache.ensureLoaded()
            #expect(fresh.id == trial * 100 + 2)
        }
    }

    @Test("Explicit cold transcription waits for keyboard prefill lease while warm reload bypasses it immediately")
    func explicitColdTranscriptionCoordinatesOnCompileLease() async throws {
        let installed = makeDummyInstalled()
        let leaseDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("companion-lease-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: leaseDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: leaseDir) }

        let warmedBox = OSAllocatedUnfairLock<Bool>(initialState: false)
        let loadObservedLeaseOwner = OSAllocatedUnfairLock<OnDeviceANECompileLease.Owner?>(initialState: nil)
        let loadCount = OSAllocatedUnfairLock<Int>(initialState: 0)

        let cache = CompanionPronunciationRuntimeCache<FakeRuntime>(
            idleTTL: .seconds(60),
            resolveInstalled: { installed },
            isAppWarmed: { warmedBox.withLock { $0 } },
            markAppWarmed: { warmedBox.withLock { $0 = true } },
            acquireColdLease: {
                try await CompanionPronunciationTranscriber.acquireCompanionLease(
                    tryAcquire: { OnDeviceANECompileLease.tryAcquire(owner: .companionSpeech, directory: leaseDir) },
                    release: { OnDeviceANECompileLease.release($0) },
                    isKeyboardWarmupInProgress: { false },
                    isKeyboardPrefillInProgress: { false },
                    pollInterval: .milliseconds(5),
                    maxWaitAttempts: 200
                )
            },
            releaseColdLease: { OnDeviceANECompileLease.release($0) },
            setCompanionWarmupActive: { _ in },
            onLoadingStateChanged: { _, _ in },
            onLoadedStateChanged: { _ in },
            loadRuntime: { _, _ in
                loadObservedLeaseOwner.withLock { $0 = OnDeviceANECompileLease.activeOwner(directory: leaseDir) }
                let n = loadCount.withLock { c -> Int in
                    c += 1
                    return c
                }
                return FakeRuntime(id: n)
            }
        )

        // Hold the compile lease as keyboard prefill before explicit transcription starts.
        let kbLease = try #require(
            OnDeviceANECompileLease.tryAcquire(owner: .keyboardPrefill, directory: leaseDir)
        )

        let coldTranscribe = Task.detached {
            try await cache.withLoadedRuntime { $0.id }
        }
        try? await Task.sleep(for: .milliseconds(30))
        // Must NOT enter Core ML load while keyboard prefill holds the lease.
        #expect(loadCount.withLock { $0 } == 0)

        OnDeviceANECompileLease.release(kbLease)
        let firstID = try await coldTranscribe.value
        #expect(firstID == 1)
        #expect(loadObservedLeaseOwner.withLock { $0 } == .companionSpeech)
        // Lease is cleanly released once cold compile finishes.
        #expect(OnDeviceANECompileLease.activeOwner(directory: leaseDir) == nil)

        // Evict cached runtime from RAM (keeping warmed-on-disk marker), re-acquire keyboard lease,
        // and confirm warm reload (~150 ms) runs immediately without waiting on the compile lease.
        await cache.evict()
        let kbLease2 = try #require(
            OnDeviceANECompileLease.tryAcquire(owner: .keyboardPrefill, directory: leaseDir)
        )
        defer { OnDeviceANECompileLease.release(kbLease2) }

        let secondID = try await cache.withLoadedRuntime { $0.id }
        #expect(secondID == 2)
        #expect(loadObservedLeaseOwner.withLock { $0 } == .keyboardPrefill)
    }

    @Test("Cold compilation fails cleanly instead of bypassing an active keyboard compile lease")
    func coldCompileNeverBypassesHeldKeyboardLease() async throws {
        let installed = makeDummyInstalled()
        let leaseDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("companion-no-bypass-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: leaseDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: leaseDir) }

        let kbLease = try #require(
            OnDeviceANECompileLease.tryAcquire(owner: .keyboardPrefill, directory: leaseDir)
        )
        defer { OnDeviceANECompileLease.release(kbLease) }

        let loadCount = OSAllocatedUnfairLock<Int>(initialState: 0)
        let cache = CompanionPronunciationRuntimeCache<FakeRuntime>(
            idleTTL: .seconds(60),
            resolveInstalled: { installed },
            isAppWarmed: { false },
            markAppWarmed: {},
            acquireColdLease: {
                try await CompanionPronunciationTranscriber.acquireCompanionLease(
                    tryAcquire: { OnDeviceANECompileLease.tryAcquire(owner: .companionSpeech, directory: leaseDir) },
                    release: { OnDeviceANECompileLease.release($0) },
                    isKeyboardWarmupInProgress: { false },
                    isKeyboardPrefillInProgress: { false },
                    pollInterval: .milliseconds(5),
                    maxWaitAttempts: 3
                )
            },
            releaseColdLease: { OnDeviceANECompileLease.release($0) },
            setCompanionWarmupActive: { _ in },
            onLoadingStateChanged: { _, _ in },
            onLoadedStateChanged: { _ in },
            loadRuntime: { _, _ in
                loadCount.withLock { $0 += 1 }
                return FakeRuntime(id: 99)
            }
        )

        do {
            _ = try await cache.withLoadedRuntime { $0.id }
            Issue.record("Expected cold transcription to fail when keyboard lease remains held")
        } catch let error as DictionaryPronunciationError {
            #expect(error == .speechSetupBusy)
        }
        #expect(loadCount.withLock { $0 } == 0)
        #expect(OnDeviceANECompileLease.activeOwner(directory: leaseDir) == .keyboardPrefill)
    }

    @Test("Cancellation right after lease acquisition releases the lease immediately with zero leak")
    func cancellationDuringLeaseAcquisitionReleasesLease() async throws {
        let installed = makeDummyInstalled()
        let leaseDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("companion-cancel-lease-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: leaseDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: leaseDir) }

        let enteredAcquire = AsyncStream<Void>.makeStream()
        let allowReturn = AsyncStream<Void>.makeStream()
        let releasedCount = OSAllocatedUnfairLock<Int>(initialState: 0)

        let cache = CompanionPronunciationRuntimeCache<FakeRuntime>(
            idleTTL: .seconds(60),
            resolveInstalled: { installed },
            isAppWarmed: { false },
            markAppWarmed: {},
            acquireColdLease: {
                let token = try #require(
                    OnDeviceANECompileLease.tryAcquire(owner: .companionSpeech, directory: leaseDir)
                )
                enteredAcquire.continuation.yield()
                for await _ in allowReturn.stream { break }
                // Return the already-acquired token even though the task is now cancelled;
                // `runSharedLoad`'s pre-registered `defer` must release it before throwing.
                return token
            },
            releaseColdLease: { token in
                releasedCount.withLock { $0 += 1 }
                OnDeviceANECompileLease.release(token)
            },
            setCompanionWarmupActive: { _ in },
            onLoadingStateChanged: { _, _ in },
            onLoadedStateChanged: { _ in },
            loadRuntime: { _, _ in FakeRuntime(id: 1) }
        )

        let loadTask = Task.detached {
            try await cache.ensureLoaded()
        }
        for await _ in enteredAcquire.stream { break }
        #expect(OnDeviceANECompileLease.activeOwner(directory: leaseDir) == .companionSpeech)

        await cache.evict()
        allowReturn.continuation.yield()
        allowReturn.continuation.finish()

        switch await loadTask.result {
        case .success:
            Issue.record("Expected evicted load to fail with CancellationError")
        case .failure(let error):
            #expect(error is CancellationError)
        }
        #expect(releasedCount.withLock { $0 } == 1)
        #expect(OnDeviceANECompileLease.activeOwner(directory: leaseDir) == nil)
    }
}

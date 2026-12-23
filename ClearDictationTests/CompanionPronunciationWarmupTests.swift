import Foundation
import os
import Testing
import UIKit
@testable import ClearDictation

@MainActor
final class CompanionPronunciationWarmupTests {
    private final class Harness: @unchecked Sendable {
        var isAppRuntimeWarmed = false
        var isCohereInstalled = true
        var isCohereDownloadBusy = false
        var isLocalCleanupDownloadBusy = false
        var isKeyboardWarmupInProgress = false
        var isKeyboardPrefillWarmupInProgress = false
        var isKeyboardSpeechWarmupRecorded = true
        var needsKeyboardLocalCleanupWarmup = false
        var now = Date(timeIntervalSince1970: 1_700_000_000)

        var prewarmPriorities: [TaskPriority] = []
        var evictCount = 0
        var clearCompanionFlagCount = 0
        var clearMarkerCount = 0
        var beganBackgroundTasks: [(name: String, id: UIBackgroundTaskIdentifier, expire: @MainActor @Sendable () -> Void)] = []
        var endedBackgroundTaskIDs: [UIBackgroundTaskIdentifier] = []
        private var nextTaskID = 100

        func makeDependencies(
            pollInterval: Duration = .milliseconds(10),
            maxPolls: Int = 50
        ) -> CompanionPronunciationWarmup.Dependencies {
            CompanionPronunciationWarmup.Dependencies(
                isAppRuntimeWarmed: { [self] in self.isAppRuntimeWarmed },
                isCohereInstalled: { [self] in self.isCohereInstalled },
                isCohereDownloadBusy: { [self] in self.isCohereDownloadBusy },
                isLocalCleanupDownloadBusy: { [self] in self.isLocalCleanupDownloadBusy },
                isKeyboardWarmupInProgress: { [self] in self.isKeyboardWarmupInProgress },
                isKeyboardPrefillWarmupInProgress: { [self] in self.isKeyboardPrefillWarmupInProgress },
                isKeyboardSpeechWarmupRecorded: { [self] in self.isKeyboardSpeechWarmupRecorded },
                needsKeyboardLocalCleanupWarmup: { [self] in self.needsKeyboardLocalCleanupWarmup },
                prewarmAction: { [self] priority in
                    await MainActor.run {
                        self.prewarmPriorities.append(priority)
                    }
                },
                evictAction: { [self] in
                    await MainActor.run {
                        self.evictCount += 1
                    }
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

    private func waitUntil(
        timeout: Duration = .seconds(1),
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
}

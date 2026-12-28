import ClearDictationKit
import CoreML
import Foundation
import Observation
import os
import UIKit

@MainActor
@Observable
final class LocalCleanupDownloadManager {
    enum State: Equatable {
        case notInstalled
        case downloading(received: Int64, total: Int64)
        case preparing
        case ready(bytesOnDisk: Int64)
        case failed(String)
    }

    static let shared = LocalCleanupDownloadManager()
    private static let logger = Logger(subsystem: "wehbellc.ClearDictation", category: "LocalCleanupDownload")
    static let aneVerificationFailedMessage =
        "Clear Cleanup could not verify 100% Neural Engine execution on this device."

    private(set) var state: State = .notInstalled
    private(set) var hasResolvedStatus = false
    private(set) var wasKeyboardLoadInterrupted = false
    private(set) var keyboardLoadDiagnostic: String?
    private(set) var hasPartialDownload = false
    private(set) var partialDownloadBytes: Int64 = 0
    private(set) var isPausedForBackground = false
    private(set) var hasInstalledFiles = false
    private(set) var isKeyboardRuntimeWarmed = false

    @ObservationIgnored private var downloadTask: Task<Void, Never>?
    @ObservationIgnored private var pendingCleanupTask: Task<Void, Never>?
    @ObservationIgnored private var statusCheckTask: Task<Void, Never>?
    @ObservationIgnored private var generation: UInt64 = 0
    @ObservationIgnored private var lastProgressSequence: UInt64 = 0
    @ObservationIgnored private let backgroundTaskLock = OSAllocatedUnfairLock<UIBackgroundTaskIdentifier>(initialState: .invalid)
    @ObservationIgnored private let backgroundExpiredLock = OSAllocatedUnfairLock<Bool>(initialState: false)
    @ObservationIgnored var onDownloadCompleted: ((Bool) -> Void)?
    @ObservationIgnored var onDownloadPausedForBackground: (() -> Void)?

    init(autoRefresh: Bool = true) {
        if autoRefresh {
            refreshStatus()
        }
    }

    var isInstalled: Bool {
        if case .ready = state { return true }
        return false
    }

    var isFailed: Bool {
        if case .failed = state { return true }
        return false
    }

    var isBusy: Bool {
        switch state {
        case .downloading, .preparing:
            true
        default:
            false
        }
    }

    var isKeyboardHardwareEligible: Bool {
        LocalCleanupModelStore.isKeyboardEligible()
    }

    var needsKeyboardOptimization: Bool {
        isInstalled && isKeyboardHardwareEligible && !isKeyboardRuntimeWarmed
    }

    func refreshKeyboardWarmupStatus() {
        let warmed = LocalCleanupModelStore.isKeyboardFullWarmupRecorded()
        if isKeyboardRuntimeWarmed != warmed {
            isKeyboardRuntimeWarmed = warmed
        }
    }

    var isDownloadConfigured: Bool {
        LocalCleanupModelStore.release.isDownloadConfigured
    }

    var downloadSizeFormatted: String {
        ByteCountFormatter.string(fromByteCount: LocalCleanupModelStore.release.bytes, countStyle: .file)
    }

    func refreshStatus() {
        let guardStore = LocalCleanupModelStore.makeLoadGuard()
        wasKeyboardLoadInterrupted = guardStore.lastLoadWasInterrupted
        keyboardLoadDiagnostic = guardStore.lastDiagnostic
        refreshKeyboardWarmupStatus()
        guard downloadTask == nil else { return }
        let activeGen = generation
        let priorCleanup = pendingCleanupTask

        statusCheckTask?.cancel()
        statusCheckTask = Task.detached(priority: .utility) { [weak self] in
            await priorCleanup?.value
            guard !Task.isCancelled else { return }
            let installed = LocalCleanupModelStore.installed()
            guard !Task.isCancelled else { return }
            let bytes = installed != nil
                ? CohereNanoModelStore.bytesOnDisk(at: LocalCleanupModelStore.directory)
                : 0
            let isPlanMarkedUnsupported = installed.map {
                LocalCleanupModelStore.isANEPlanMarkedUnsupported(for: $0.marker)
            } ?? false
            let partialSize = BackgroundModelDownloadService.shared.savedPartialBytes(for: .localCleanup)
            let hasResumable = BackgroundModelDownloadService.shared.hasResumableDownload(for: .localCleanup)
            let hasCompletedArchive = BackgroundModelDownloadService.shared.hasCompletedArchiveReadyToInstall(for: .localCleanup)
            await MainActor.run { [weak self] in
                guard let self, self.generation == activeGen, self.downloadTask == nil else { return }
                self.statusCheckTask = nil
                self.hasResolvedStatus = true
                let validPartialBytes = (installed == nil && partialSize > 0 && partialSize <= LocalCleanupModelStore.release.bytes)
                    ? partialSize
                    : 0
                self.partialDownloadBytes = validPartialBytes
                self.hasPartialDownload = (installed == nil) && (validPartialBytes > 0 || hasResumable)
                self.hasInstalledFiles = installed != nil
                if installed != nil {
                    self.state = Self.resolvedStateForInstalledModel(
                        bytesOnDisk: bytes,
                        isPlanMarkedUnsupported: isPlanMarkedUnsupported
                    )
                } else if hasCompletedArchive
                    && UIApplication.shared.applicationState == .active
                    && !CohereNanoDownloadManager.shared.isBusy {
                    self.startDownload()
                } else if case .failed = self.state {
                    // Preserve visible failure message until user retries or dismisses.
                } else {
                    self.state = .notInstalled
                }
            }
        }
    }

    static func resolvedStateForInstalledModel(
        bytesOnDisk bytes: Int64,
        isPlanMarkedUnsupported: Bool
    ) -> State {
        if isPlanMarkedUnsupported {
            return .failed(aneVerificationFailedMessage)
        }
        return .ready(bytesOnDisk: bytes)
    }

    func resetKeyboardCrashGuard() {
        LocalCleanupModelStore.makeLoadGuard().reset()
        wasKeyboardLoadInterrupted = false
        keyboardLoadDiagnostic = nil
        refreshStatus()
    }

    func startDownload() {
        guard downloadTask == nil else { return }
        if case .ready = state {
            refreshStatus()
            return
        }
        // When the exact current official release is already compiled on disk, avoid re-downloading
        // 1.23 GB. Never short-circuit a `local:` dev install so `LocalCleanupInstaller.install(...)`
        // can replace it with the official SHA-256 release.
        if let installed = LocalCleanupModelStore.installed(),
           installed.marker == LocalCleanupModelStore.release.sha256 {
            if LocalCleanupModelStore.isANEPlanMarkedUnsupported(for: installed.marker) {
                LocalCleanupModelStore.clearANEPlanVerification()
            }
            refreshStatus()
            return
        }
        guard isDownloadConfigured else {
            state = .failed(LocalCleanupInstaller.InstallError.releaseNotConfigured.localizedDescription)
            return
        }

        statusCheckTask?.cancel()
        statusCheckTask = nil
        isPausedForBackground = false
        let priorCleanup = pendingCleanupTask
        generation &+= 1
        let activeGen = generation
        lastProgressSequence = 0
        let totalExpected = LocalCleanupModelStore.release.bytes
        let initialReceived: Int64 = (priorCleanup == nil && partialDownloadBytes > 0 && partialDownloadBytes <= totalExpected)
            ? partialDownloadBytes
            : 0
        hasResolvedStatus = true
        state = .downloading(received: initialReceived, total: totalExpected)
        beginBackgroundWork(name: "ClearDictation.LocalCleanupInstall")

        let progressSeq = OSAllocatedUnfairLock<UInt64>(initialState: 0)
        let onProgress: @Sendable (Int64, Int64) -> Void = { [weak self] received, total in
            let seq = progressSeq.withLock { current -> UInt64 in
                current &+= 1
                return current
            }
            Task { @MainActor [weak self] in
                guard let self,
                      self.generation == activeGen,
                      seq > self.lastProgressSequence,
                      case .downloading = self.state else { return }
                self.lastProgressSequence = seq
                self.state = .downloading(received: received, total: total)
            }
        }
        let onPreparing: @Sendable () -> Void = { [weak self] in
            Task { @MainActor [weak self] in
                guard let self,
                      self.generation == activeGen,
                      case .downloading = self.state else { return }
                self.state = .preparing
            }
        }

        downloadTask = Task.detached(priority: .userInitiated) { [weak self] in
            await priorCleanup?.value
            do {
                try Task.checkCancellation()
                try await LocalCleanupInstaller.install(
                    fetch: { partialURL in
                        do {
                            try await BackgroundModelDownloadService.shared.download(
                                kind: .localCleanup,
                                from: LocalCleanupModelStore.release.downloadURL,
                                to: partialURL,
                                expectedBytes: LocalCleanupModelStore.release.bytes,
                                progress: onProgress
                            )
                        } catch let bgError as BackgroundDownloadError {
                            switch bgError {
                            case .badStatus(let status):
                                throw LocalCleanupInstaller.InstallError.badStatus(status)
                            case .sizeMismatch(let got, let expected):
                                throw LocalCleanupInstaller.InstallError.sizeMismatch(got: got, expected: expected)
                            case .interrupted(let received, let expected):
                                throw LocalCleanupInstaller.InstallError.downloadInterrupted(received: received, expected: expected)
                            case .unexpectedResponse:
                                throw LocalCleanupInstaller.InstallError.unexpectedResponse
                            case .cancelled:
                                throw CancellationError()
                            }
                        }
                    },
                    preparing: onPreparing
                )
                guard !Task.isCancelled else {
                    await MainActor.run { [weak self] in
                        guard let self, self.generation == activeGen else { return }
                        self.endBackgroundWork()
                    }
                    return
                }
                guard let installed = LocalCleanupModelStore.installed() else {
                    throw LocalCleanupInstaller.InstallError.invalidBundle
                }

                // Hardware ANE placement is verified lazily on first keyboard load via live
                // `ledger_tag_neural_nofootprint` telemetry (with on-demand `MLComputePlan` fallback
                // only if the ledger reads zero), eliminating the slow companion-app verify pass.
                let bytes = CohereNanoModelStore.bytesOnDisk(at: LocalCleanupModelStore.directory)
                await MainActor.run { [weak self] in
                    guard let self, self.generation == activeGen else { return }
                    self.finishInstall(marker: installed.marker, bytesOnDisk: bytes)
                }
            } catch {
                guard !Task.isCancelled, !(error is CancellationError) else {
                    await MainActor.run { [weak self] in
                        guard let self, self.generation == activeGen else { return }
                        self.endBackgroundWork()
                    }
                    return
                }
                let message = error.localizedDescription
                let partialSize = BackgroundModelDownloadService.shared.savedPartialBytes(for: .localCleanup)
                let hasResumable = BackgroundModelDownloadService.shared.hasResumableDownload(for: .localCleanup)
                let validPartialBytes = (partialSize > 0 && partialSize <= totalExpected) ? partialSize : 0
                let wasBackgroundExpired = self?.backgroundExpiredLock.withLock { $0 } ?? false
                await MainActor.run { [weak self] in
                    guard let self, self.generation == activeGen else { return }
                    let appNotActive = UIApplication.shared.applicationState != .active
                    let isInterruptibleTransferError: Bool = {
                        if let installError = error as? LocalCleanupInstaller.InstallError {
                            if case .downloadInterrupted = installError { return true }
                            return false
                        }
                        return error is URLError
                    }()
                    self.partialDownloadBytes = validPartialBytes
                    self.hasPartialDownload = validPartialBytes > 0 || hasResumable
                    self.downloadTask = nil
                    self.endBackgroundWork()
                    if (wasBackgroundExpired || appNotActive) && isInterruptibleTransferError {
                        self.isPausedForBackground = true
                        self.state = .notInstalled
                        self.onDownloadPausedForBackground?()
                    } else {
                        self.isPausedForBackground = false
                        self.state = .failed(message)
                        self.onDownloadCompleted?(false)
                    }
                }
            }
        }
    }

    func cancelDownload() {
        generation &+= 1
        let activeGen = generation
        let previousTask = downloadTask
        let previousCleanup = pendingCleanupTask
        downloadTask = nil
        statusCheckTask?.cancel()
        statusCheckTask = nil
        previousTask?.cancel()
        BackgroundModelDownloadService.shared.cancel(kind: .localCleanup, discardPartial: true)
        endBackgroundWork()
        isPausedForBackground = false
        hasPartialDownload = false
        partialDownloadBytes = 0
        hasInstalledFiles = false
        isKeyboardRuntimeWarmed = false
        state = .notInstalled
        onDownloadCompleted?(false)

        pendingCleanupTask = Task.detached(priority: .utility) { [weak self] in
            await previousCleanup?.value
            _ = await previousTask?.value
            LocalCleanupInstaller.removePartial()
            await MainActor.run { [weak self] in
                guard let self, self.generation == activeGen else { return }
                self.pendingCleanupTask = nil
                self.refreshStatus()
            }
        }
    }

    func discardPartialDownload() {
        guard downloadTask == nil else { return }
        generation &+= 1
        let activeGen = generation
        statusCheckTask?.cancel()
        statusCheckTask = nil
        hasPartialDownload = false
        partialDownloadBytes = 0
        if case .failed = state {
            state = .notInstalled
        }
        let previousCleanup = pendingCleanupTask
        pendingCleanupTask = Task.detached(priority: .utility) { [weak self] in
            await previousCleanup?.value
            BackgroundModelDownloadService.shared.discardResumeData(for: .localCleanup)
            LocalCleanupInstaller.removePartial()
            await MainActor.run { [weak self] in
                guard let self, self.generation == activeGen else { return }
                self.pendingCleanupTask = nil
            }
        }
    }

    func removeModel() {
        generation &+= 1
        let activeGen = generation
        let previousTask = downloadTask
        let previousCleanup = pendingCleanupTask
        downloadTask = nil
        statusCheckTask?.cancel()
        statusCheckTask = nil
        previousTask?.cancel()
        BackgroundModelDownloadService.shared.cancel(kind: .localCleanup, discardPartial: true)
        endBackgroundWork()
        LocalCleanupModelStore.clearANEPlanVerification()
        LocalCleanupModelStore.clearKeyboardRuntimeWarmup()
        hasResolvedStatus = true
        LocalCleanupModelStore.makeLoadGuard().reset()
        wasKeyboardLoadInterrupted = false
        keyboardLoadDiagnostic = nil
        hasPartialDownload = false
        partialDownloadBytes = 0
        isPausedForBackground = false
        hasInstalledFiles = false
        isKeyboardRuntimeWarmed = false
        state = .notInstalled
        onDownloadCompleted?(false)

        pendingCleanupTask = Task.detached(priority: .utility) { [weak self] in
            await previousCleanup?.value
            _ = await previousTask?.value
            await LocalCleanupRuntimeCache.shared.evictNow()
            _ = LocalCleanupInstaller.remove()
            await MainActor.run { [weak self] in
                guard let self, self.generation == activeGen else { return }
                self.pendingCleanupTask = nil
            }
        }
    }

    // MARK: - Private

    private func finishInstall(marker: String, bytesOnDisk bytes: Int64) {
        Self.logger.info("Clear Cleanup installed (\(marker.prefix(16), privacy: .public), \(bytes >> 20, privacy: .public) MB)")
        hasInstalledFiles = true
        LocalCleanupModelStore.makeLoadGuard().reset(clearFailureDiagnostic: false)
        wasKeyboardLoadInterrupted = false
        keyboardLoadDiagnostic = nil
        hasPartialDownload = false
        partialDownloadBytes = 0
        isPausedForBackground = false
        downloadTask = nil
        endBackgroundWork()
        hasResolvedStatus = true
        refreshKeyboardWarmupStatus()
        state = .ready(bytesOnDisk: bytes)
        onDownloadCompleted?(true)
        CompanionPronunciationWarmup.shared.recheckPendingPrewarmIfNeeded()
    }

    private func beginBackgroundWork(name: String) {
        endBackgroundWork()
        backgroundExpiredLock.withLock { $0 = false }
        UIApplication.shared.isIdleTimerDisabled = true
        let lock = backgroundTaskLock
        let expiredFlag = backgroundExpiredLock
        let newID = UIApplication.shared.beginBackgroundTask(withName: name) {
            expiredFlag.withLock { $0 = true }
            // End the background assertion synchronously. Background URLSession downloads
            // continue natively inside nsurlsessiond after the app suspends.
            let expiredID = lock.withLock { current -> UIBackgroundTaskIdentifier in
                let id = current
                current = .invalid
                return id
            }
            if expiredID != .invalid {
                UIApplication.shared.endBackgroundTask(expiredID)
            }
        }
        lock.withLock { $0 = newID }
    }

    func resumeIfPausedForBackground() {
        if isPausedForBackground, downloadTask == nil, !isInstalled {
            isPausedForBackground = false
            startDownload()
            return
        }
        if downloadTask == nil, !isInstalled,
           !CohereNanoDownloadManager.shared.isBusy,
           BackgroundModelDownloadService.shared.hasCompletedArchiveReadyToInstall(for: .localCleanup) {
            startDownload()
        }
    }

    private func endBackgroundWork() {
        let activeID = backgroundTaskLock.withLock { current -> UIBackgroundTaskIdentifier in
            let id = current
            current = .invalid
            return id
        }
        // Restore auto-lock even when iOS already expired (and cleared) the background assertion.
        if !CohereNanoDownloadManager.shared.isBusy {
            UIApplication.shared.isIdleTimerDisabled = false
        }
        guard activeID != .invalid else { return }
        UIApplication.shared.endBackgroundTask(activeID)
    }
}

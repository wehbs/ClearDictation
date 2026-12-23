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
        case warmingNeuralEngine
        case ready(bytesOnDisk: Int64, aneWarmed: Bool)
        case failed(String)
    }

    enum VerificationFailureKind: Equatable {
        case unsupported
        case inconclusive
    }

    static let shared = LocalCleanupDownloadManager()
    private static let logger = Logger(subsystem: "wehbellc.ClearDictation", category: "LocalCleanupDownload")
    private static let aneWarmedTokenKey = "cleardictation.localCleanup.aneWarmedToken"
    static let aneVerificationFailedMessage =
        "Clear Cleanup could not verify 100% Neural Engine execution on this device."
    static let aneVerificationInconclusiveMessage =
        "Could not finish verifying Clear Cleanup on the Neural Engine. Tap Retry to try again."

    private(set) var state: State = .notInstalled
    private(set) var hasResolvedStatus = false
    private(set) var wasKeyboardLoadInterrupted = false
    private(set) var keyboardLoadDiagnostic: String?
    private(set) var verificationDiagnostic: String?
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
    @ObservationIgnored private var aneWarmupFailedToken: String?
    @ObservationIgnored private var aneWarmupFailureKind: VerificationFailureKind?
    @ObservationIgnored private let backgroundTaskLock = OSAllocatedUnfairLock<UIBackgroundTaskIdentifier>(initialState: .invalid)
    @ObservationIgnored private let backgroundExpiredLock = OSAllocatedUnfairLock<Bool>(initialState: false)
    @ObservationIgnored private let sharedDefaults: UserDefaults
    @ObservationIgnored var onDownloadCompleted: ((Bool) -> Void)?
    @ObservationIgnored var onDownloadPausedForBackground: (() -> Void)?

    init(
        sharedDefaults: UserDefaults = UserDefaults(suiteName: ClearDictationConstants.appGroupID) ?? .standard,
        autoRefresh: Bool = true
    ) {
        self.sharedDefaults = sharedDefaults
        if autoRefresh {
            refreshStatus()
        }
    }

    static func failureMessage(for kind: VerificationFailureKind?) -> String {
        switch kind {
        case .inconclusive:
            aneVerificationInconclusiveMessage
        case .unsupported, nil:
            aneVerificationFailedMessage
        }
    }

    var isInstalled: Bool {
        if case .ready(_, let aneWarmed) = state { return aneWarmed }
        return false
    }

    var isFailed: Bool {
        if case .failed = state { return true }
        return false
    }

    var isBusy: Bool {
        switch state {
        case .downloading, .preparing, .warmingNeuralEngine:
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
        let warmed = LocalCleanupModelStore.isKeyboardWarmupRecorded()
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
            let anePlanVerified = installed.map { LocalCleanupModelStore.isANEPlanVerified(for: $0.marker) } ?? false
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
                if let installed {
                    if let resolved = self.resolvedStateForInstalledModel(
                        marker: installed.marker,
                        bytesOnDisk: bytes,
                        anePlanVerified: anePlanVerified
                    ) {
                        if case .ready = resolved {
                            self.aneWarmupFailedToken = nil
                            self.aneWarmupFailureKind = nil
                            self.verificationDiagnostic = nil
                        }
                        self.state = resolved
                    } else {
                        self.warmNeuralEngineInApp(installed: installed)
                    }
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

    func resetKeyboardCrashGuard() {
        LocalCleanupModelStore.makeLoadGuard().reset()
        wasKeyboardLoadInterrupted = false
        keyboardLoadDiagnostic = nil
        aneWarmupFailedToken = nil
        aneWarmupFailureKind = nil
        verificationDiagnostic = nil
        refreshStatus()
    }

    func startDownload() {
        guard downloadTask == nil else { return }
        if case .ready = state {
            refreshStatus()
            return
        }
        // When the exact current official release is already compiled on disk, re-verify in place
        // instead of re-downloading 1.23 GB. Never short-circuit a `local:` dev install so
        // `LocalCleanupInstaller.install(...)` can replace it with the official SHA-256 release.
        if let installed = LocalCleanupModelStore.installed(),
           installed.marker == LocalCleanupModelStore.release.sha256 {
            aneWarmupFailedToken = nil
            aneWarmupFailureKind = nil
            verificationDiagnostic = nil
            warmNeuralEngineInApp(installed: installed)
            return
        }
        guard isDownloadConfigured else {
            state = .failed(LocalCleanupInstaller.InstallError.releaseNotConfigured.localizedDescription)
            return
        }

        statusCheckTask?.cancel()
        statusCheckTask = nil
        isPausedForBackground = false
        aneWarmupFailedToken = nil
        aneWarmupFailureKind = nil
        verificationDiagnostic = nil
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

                await MainActor.run { [weak self] in
                    guard let self, self.generation == activeGen else { return }
                    self.state = .warmingNeuralEngine
                }
                let expectsPrefill = LocalCleanupModelStore.metadataDeclaresPrefillChunk(at: installed.metadata)
                let planResult: NeuralEngineComputePlanResult = Task.isCancelled
                    ? .inconclusive("cancelled")
                    : await NeuralEngineComputePlanInspector.verifyLocalCleanupModel(
                        at: installed.model,
                        expectsPrefill: expectsPrefill
                    )
                guard !Task.isCancelled else {
                    await MainActor.run { [weak self] in
                        guard let self, self.generation == activeGen else { return }
                        self.endBackgroundWork()
                    }
                    return
                }
                Self.persistVerificationResult(planResult, for: installed.marker)
                let bytes = CohereNanoModelStore.bytesOnDisk(at: LocalCleanupModelStore.directory)
                await MainActor.run { [weak self] in
                    guard let self, self.generation == activeGen else { return }
                    self.applyVerificationResult(
                        planResult,
                        for: installed.marker,
                        bytesOnDisk: bytes,
                        clearPartialFlag: true
                    )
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
        sharedDefaults.removeObject(forKey: Self.aneWarmedTokenKey)
        LocalCleanupModelStore.clearANEPlanVerification()
        LocalCleanupModelStore.clearKeyboardRuntimeWarmup()
        hasResolvedStatus = true
        aneWarmupFailedToken = nil
        aneWarmupFailureKind = nil
        verificationDiagnostic = nil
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

    private func warmNeuralEngineInApp(installed: LocalCleanupModelStore.Installed) {
        guard downloadTask == nil else { return }
        generation &+= 1
        let activeGen = generation
        state = .warmingNeuralEngine
        beginBackgroundWork(name: "ClearDictation.LocalCleanupWarmup")

        downloadTask = Task.detached(priority: .userInitiated) { [weak self] in
            let expectsPrefill = LocalCleanupModelStore.metadataDeclaresPrefillChunk(at: installed.metadata)
            let planResult: NeuralEngineComputePlanResult = Task.isCancelled
                ? .inconclusive("cancelled")
                : await NeuralEngineComputePlanInspector.verifyLocalCleanupModel(
                    at: installed.model,
                    expectsPrefill: expectsPrefill
                )
            guard !Task.isCancelled else {
                await MainActor.run { [weak self] in
                    guard let self, self.generation == activeGen else { return }
                    self.endBackgroundWork()
                }
                return
            }
            Self.persistVerificationResult(planResult, for: installed.marker)
            let bytes = CohereNanoModelStore.bytesOnDisk(at: LocalCleanupModelStore.directory)
            await MainActor.run { [weak self] in
                guard let self, self.generation == activeGen else { return }
                self.applyVerificationResult(
                    planResult,
                    for: installed.marker,
                    bytesOnDisk: bytes,
                    clearPartialFlag: false
                )
            }
        }
    }

    nonisolated private static func persistVerificationResult(
        _ planResult: NeuralEngineComputePlanResult,
        for marker: String
    ) {
        switch planResult {
        case .supported:
            LocalCleanupModelStore.markANEPlanVerified(for: marker)
        case .unsupported:
            LocalCleanupModelStore.markANEPlanUnsupported(for: marker)
        case .inconclusive:
            // Never wipe existing valid verification or keyboard warmup markers on transient/inconclusive checks.
            break
        }
    }

    func applyVerificationResult(
        _ planResult: NeuralEngineComputePlanResult,
        for marker: String,
        bytesOnDisk bytes: Int64,
        clearPartialFlag: Bool,
        isPlanAlreadyVerified: Bool? = nil
    ) {
        let expectedToken = LocalCleanupModelStore.aneVerificationToken(for: marker)
        hasInstalledFiles = true
        switch planResult {
        case .supported:
            Self.logger.info("Clear Local ANE verification succeeded for \(marker.prefix(16), privacy: .public)")
            sharedDefaults.set(expectedToken, forKey: Self.aneWarmedTokenKey)
            aneWarmupFailedToken = nil
            aneWarmupFailureKind = nil
            verificationDiagnostic = nil
            LocalCleanupModelStore.makeLoadGuard().reset(clearFailureDiagnostic: false)
            wasKeyboardLoadInterrupted = false
            keyboardLoadDiagnostic = nil
            state = .ready(bytesOnDisk: bytes, aneWarmed: true)
        case .unsupported(let reason):
            Self.logger.error("Clear Local ANE verification unsupported: \(reason, privacy: .public)")
            sharedDefaults.removeObject(forKey: Self.aneWarmedTokenKey)
            aneWarmupFailedToken = expectedToken
            aneWarmupFailureKind = .unsupported
            verificationDiagnostic = reason
            state = .failed(Self.aneVerificationFailedMessage)
        case .inconclusive(let reason):
            Self.logger.error("Clear Local ANE verification inconclusive: \(reason, privacy: .public)")
            let alreadyVerified = isPlanAlreadyVerified ?? LocalCleanupModelStore.isANEPlanVerified(for: marker)
            if alreadyVerified {
                aneWarmupFailedToken = nil
                aneWarmupFailureKind = nil
                verificationDiagnostic = nil
                state = .ready(bytesOnDisk: bytes, aneWarmed: true)
            } else {
                aneWarmupFailedToken = expectedToken
                aneWarmupFailureKind = .inconclusive
                verificationDiagnostic = reason
                state = .failed(Self.aneVerificationInconclusiveMessage)
            }
        }
        if clearPartialFlag {
            hasPartialDownload = false
            partialDownloadBytes = 0
        }
        isPausedForBackground = false
        downloadTask = nil
        endBackgroundWork()
        hasResolvedStatus = true
        refreshKeyboardWarmupStatus()
        onDownloadCompleted?(isInstalled)
    }

    func resolvedStateForInstalledModel(
        marker: String,
        bytesOnDisk bytes: Int64,
        anePlanVerified: Bool
    ) -> State? {
        let expectedToken = LocalCleanupModelStore.aneVerificationToken(for: marker)
        let warmedToken = sharedDefaults.string(forKey: Self.aneWarmedTokenKey)
        if warmedToken == expectedToken && anePlanVerified {
            return .ready(bytesOnDisk: bytes, aneWarmed: true)
        }
        if aneWarmupFailedToken == expectedToken {
            return .failed(Self.failureMessage(for: aneWarmupFailureKind))
        }
        return nil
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
        guard activeID != .invalid else { return }
        if !CohereNanoDownloadManager.shared.isBusy {
            UIApplication.shared.isIdleTimerDisabled = false
        }
        UIApplication.shared.endBackgroundTask(activeID)
    }
}

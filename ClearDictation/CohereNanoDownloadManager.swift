import ClearDictationKit
import CoreML
import Foundation
import Observation
import os
import UIKit

@MainActor
@Observable
final class CohereNanoDownloadManager {
    enum State: Equatable {
        case notInstalled
        case downloading(received: Int64, total: Int64)
        case preparing
        case warmingNeuralEngine
        case ready(bytesOnDisk: Int64, aneWarmed: Bool)
        case failed(String)
    }

    enum AppleSpeechStatus: Equatable {
        case checking(languageCode: String)
        case needsDownload(languageCode: String)
        case downloading(languageCode: String)
        case ready(languageCode: String)
        case unsupported(languageCode: String)
        case failed(languageCode: String, message: String)
    }

    static let shared = CohereNanoDownloadManager()
    private static let logger = Logger(subsystem: "wehbellc.ClearDictation", category: "CohereNanoDownload")
    private static let aneWarmedSHAKey = "cleardictation.cohereNano.aneWarmedSHA"

    private(set) var state: State = .notInstalled
    private(set) var hasResolvedStatus = false
    private(set) var isKeyboardRuntimeWarmed = false
    private(set) var isKeyboardWarmupInProgress = false
    private(set) var wasKeyboardLoadInterrupted = false
    private(set) var keyboardLoadDiagnostic: String?
    private(set) var hasPartialDownload = false
    private(set) var partialDownloadBytes: Int64 = 0
    private(set) var isPausedForBackground = false
    private(set) var hasLegacyInstall = false
    private(set) var appleSpeechStatuses: [String: AppleSpeechStatus] = [:]

    var appleSpeechStatus: AppleSpeechStatus {
        appleSpeechStatuses[lastActiveAppleSpeechLanguage]
            ?? .checking(languageCode: lastActiveAppleSpeechLanguage)
    }

    func appleSpeechStatus(for languageCode: String) -> AppleSpeechStatus {
        appleSpeechStatuses[languageCode] ?? .needsDownload(languageCode: languageCode)
    }

    @ObservationIgnored private var lastActiveAppleSpeechLanguage: String = "en"
    @ObservationIgnored private var downloadTask: Task<Void, Never>?
    @ObservationIgnored private var pendingCleanupTask: Task<Void, Never>?
    @ObservationIgnored private var statusCheckTask: Task<Void, Never>?
    @ObservationIgnored private var appleSpeechCheckTasks: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var appleSpeechPrepareTasks: [String: Task<Bool, Never>] = [:]
    @ObservationIgnored private var generation: UInt64 = 0
    @ObservationIgnored private var lastProgressSequence: UInt64 = 0
    @ObservationIgnored private var aneWarmupFailedToken: String?
    @ObservationIgnored private let backgroundTaskLock = OSAllocatedUnfairLock<UIBackgroundTaskIdentifier>(initialState: .invalid)
    @ObservationIgnored private let backgroundExpiredLock = OSAllocatedUnfairLock<Bool>(initialState: false)
    @ObservationIgnored private let sharedDefaults: UserDefaults =
        UserDefaults(suiteName: ClearDictationConstants.appGroupID) ?? .standard
    @ObservationIgnored var onDownloadCompleted: ((Bool) -> Void)?
    @ObservationIgnored var onDownloadPausedForBackground: (() -> Void)?

    init() {
        isKeyboardRuntimeWarmed = CohereNanoModelStore.isKeyboardWarmupRecorded()
        isKeyboardWarmupInProgress = CohereNanoModelStore.isKeyboardWarmupInProgress()
        refreshStatus()
    }

    var isInstalled: Bool {
        if case .ready = state { return true }
        return false
    }

    var needsKeyboardOptimization: Bool {
        isInstalled && isKeyboardHardwareEligible && !isKeyboardRuntimeWarmed
    }

    func refreshKeyboardWarmupStatus() {
        let warmed = CohereNanoModelStore.isKeyboardWarmupRecorded()
        if isKeyboardRuntimeWarmed != warmed {
            isKeyboardRuntimeWarmed = warmed
        }
        let active = CohereNanoModelStore.isKeyboardWarmupInProgress()
        if isKeyboardWarmupInProgress != active {
            isKeyboardWarmupInProgress = active
        }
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
        CohereNanoModelStore.isKeyboardEligible()
    }

    var downloadSizeFormatted: String {
        ByteCountFormatter.string(fromByteCount: CohereNanoModelStore.release.bytes, countStyle: .file)
    }

    func refreshStatus() {
        refreshKeyboardWarmupStatus()
        let guardStore = CohereNanoLoadGuard()
        wasKeyboardLoadInterrupted = guardStore.lastLoadWasInterrupted
        keyboardLoadDiagnostic = guardStore.lastDiagnostic
        guard downloadTask == nil else { return }
        let activeGen = generation
        let warmedToken = sharedDefaults.string(forKey: Self.aneWarmedSHAKey)
        let failedToken = aneWarmupFailedToken
        let priorCleanup = pendingCleanupTask

        statusCheckTask?.cancel()
        statusCheckTask = Task.detached(priority: .utility) { [weak self] in
            await priorCleanup?.value
            guard !Task.isCancelled else { return }
            let installed = CohereNanoModelStore.installed()
            guard !Task.isCancelled else { return }
            let bytes = installed != nil
                ? CohereNanoModelStore.bytesOnDisk(at: CohereNanoModelStore.directory)
                : 0
            let anePlanVerified = CohereNanoModelStore.isANEPlanVerified()
            let partialSize = BackgroundModelDownloadService.shared.savedPartialBytes(for: .cohereNano)
            let hasResumable = BackgroundModelDownloadService.shared.hasResumableDownload(for: .cohereNano)
            let hasCompletedArchive = BackgroundModelDownloadService.shared.hasCompletedArchiveReadyToInstall(for: .cohereNano)
            let legacyExists = CohereNanoModelStore.hasLegacyInstall()
            await MainActor.run { [weak self] in
                guard let self, self.generation == activeGen, self.downloadTask == nil else { return }
                self.statusCheckTask = nil
                self.hasResolvedStatus = true
                self.refreshKeyboardWarmupStatus()
                let validPartialBytes = (installed == nil && partialSize > 0 && partialSize <= CohereNanoModelStore.release.bytes)
                    ? partialSize
                    : 0
                self.partialDownloadBytes = validPartialBytes
                self.hasPartialDownload = (installed == nil) && (validPartialBytes > 0 || hasResumable)
                self.hasLegacyInstall = (installed == nil) && legacyExists
                if let installed {
                    let expectedToken = CohereNanoModelStore.aneVerificationToken()
                    if warmedToken == expectedToken && anePlanVerified {
                        self.state = .ready(bytesOnDisk: bytes, aneWarmed: true)
                    } else if failedToken == expectedToken {
                        // Already attempted ANE warm-up this session; avoid infinite retry loop.
                        self.state = .ready(bytesOnDisk: bytes, aneWarmed: false)
                    } else {
                        self.warmNeuralEngineInApp(installed: installed)
                    }
                } else if hasCompletedArchive && UIApplication.shared.applicationState == .active {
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
        CohereNanoLoadGuard().reset()
        wasKeyboardLoadInterrupted = false
        keyboardLoadDiagnostic = nil
        aneWarmupFailedToken = nil
        refreshStatus()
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
           BackgroundModelDownloadService.shared.hasCompletedArchiveReadyToInstall(for: .cohereNano) {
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
        if !LocalCleanupDownloadManager.shared.isBusy {
            UIApplication.shared.isIdleTimerDisabled = false
        }
        UIApplication.shared.endBackgroundTask(activeID)
    }

    private func warmNeuralEngineInApp(installed: CohereNanoModelStore.Installed) {
        guard downloadTask == nil else { return }
        generation &+= 1
        let activeGen = generation
        state = .warmingNeuralEngine
        beginBackgroundWork(name: "ClearDictation.CohereNanoWarmup")

        downloadTask = Task.detached(priority: .userInitiated) { [weak self] in
            // Verify Neural Engine eligibility via lightweight MLComputePlan (~1 s) without
            // compiling a duplicate ~373 MB E5RT cache inside the companion app's own sandbox
            // (which the keyboard extension's separate sandbox cannot read and which would
            // contend on `aned` if the user opens Scratchpad immediately).
            let planResult: NeuralEngineComputePlanResult
            if !Task.isCancelled {
                planResult = await NeuralEngineComputePlanInspector.verifyCohereEncoder(at: installed.encoder)
            } else {
                planResult = .inconclusive("cancelled")
            }
            guard !Task.isCancelled else {
                await MainActor.run { [weak self] in
                    guard let self, self.generation == activeGen else { return }
                    self.endBackgroundWork()
                }
                return
            }
            Self.persistVerificationResult(planResult)
            let bytes = CohereNanoModelStore.bytesOnDisk(at: CohereNanoModelStore.directory)
            await MainActor.run { [weak self] in
                guard let self, self.generation == activeGen else { return }
                self.applyVerificationResult(
                    planResult,
                    bytesOnDisk: bytes,
                    clearPartialFlag: false
                )
            }
        }
    }

    nonisolated private static func persistVerificationResult(_ planResult: NeuralEngineComputePlanResult) {
        switch planResult {
        case .supported:
            CohereNanoModelStore.markANEPlanVerified()
        case .unsupported:
            CohereNanoModelStore.markANEPlanUnsupported()
        case .inconclusive:
            // Never wipe existing valid plan or keyboard warmup markers on transient/inconclusive checks.
            break
        }
    }

    private func applyVerificationResult(
        _ planResult: NeuralEngineComputePlanResult,
        bytesOnDisk bytes: Int64,
        clearPartialFlag: Bool
    ) {
        let expectedToken = CohereNanoModelStore.aneVerificationToken()
        let isVerified: Bool
        switch planResult {
        case .supported:
            Self.logger.info("Cohere Nano ANE verification succeeded")
            sharedDefaults.set(expectedToken, forKey: Self.aneWarmedSHAKey)
            aneWarmupFailedToken = nil
            CohereNanoLoadGuard().reset(clearFailureDiagnostic: false)
            wasKeyboardLoadInterrupted = false
            keyboardLoadDiagnostic = nil
            isVerified = true
        case .unsupported(let reason):
            Self.logger.error("Cohere Nano ANE verification unsupported: \(reason, privacy: .public)")
            sharedDefaults.removeObject(forKey: Self.aneWarmedSHAKey)
            aneWarmupFailedToken = expectedToken
            isVerified = false
        case .inconclusive(let reason):
            Self.logger.error("Cohere Nano ANE verification inconclusive: \(reason, privacy: .public)")
            if CohereNanoModelStore.isANEPlanVerified() {
                isVerified = true
            } else {
                aneWarmupFailedToken = expectedToken
                isVerified = false
            }
        }
        if clearPartialFlag {
            hasPartialDownload = false
            partialDownloadBytes = 0
        }
        isPausedForBackground = false
        hasLegacyInstall = false
        downloadTask = nil
        endBackgroundWork()
        hasResolvedStatus = true
        refreshKeyboardWarmupStatus()
        state = .ready(bytesOnDisk: bytes, aneWarmed: isVerified)
        onDownloadCompleted?(true)
    }

    func startDownload() {
        guard downloadTask == nil else { return }
        if case .ready = state {
            refreshStatus()
            return
        }

        statusCheckTask?.cancel()
        statusCheckTask = nil
        isPausedForBackground = false
        let priorCleanup = pendingCleanupTask
        generation &+= 1
        let activeGen = generation
        lastProgressSequence = 0
        let totalExpected = CohereNanoModelStore.release.bytes
        let initialReceived: Int64 = (priorCleanup == nil && partialDownloadBytes > 0 && partialDownloadBytes <= totalExpected)
            ? partialDownloadBytes
            : 0
        hasResolvedStatus = true
        state = .downloading(received: initialReceived, total: totalExpected)
        beginBackgroundWork(name: "ClearDictation.CohereNanoInstall")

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
            // Wait for any in-flight cancel/remove file cleanup before starting a fresh install.
            await priorCleanup?.value
            do {
                try Task.checkCancellation()
                try await CohereNanoInstaller.install(
                    fetch: { partialURL in
                        do {
                            try await BackgroundModelDownloadService.shared.download(
                                kind: .cohereNano,
                                from: CohereNanoModelStore.release.downloadURL,
                                to: partialURL,
                                expectedBytes: CohereNanoModelStore.release.bytes,
                                progress: onProgress
                            )
                        } catch let bgError as BackgroundDownloadError {
                            switch bgError {
                            case .badStatus(let status):
                                throw CohereNanoInstaller.InstallError.badStatus(status)
                            case .sizeMismatch(let got, let expected):
                                throw CohereNanoInstaller.InstallError.sizeMismatch(got: got, expected: expected)
                            case .interrupted(let received, let expected):
                                throw CohereNanoInstaller.InstallError.downloadInterrupted(received: received, expected: expected)
                            case .unexpectedResponse:
                                throw CohereNanoInstaller.InstallError.unexpectedResponse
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
                guard let installed = CohereNanoModelStore.installed() else {
                    throw CohereNanoInstaller.InstallError.invalidBundle
                }

                await MainActor.run { [weak self] in
                    guard let self, self.generation == activeGen else { return }
                    self.state = .warmingNeuralEngine
                }
                let planResult: NeuralEngineComputePlanResult
                if !Task.isCancelled {
                    planResult = await NeuralEngineComputePlanInspector.verifyCohereEncoder(at: installed.encoder)
                } else {
                    planResult = .inconclusive("cancelled")
                }
                guard !Task.isCancelled else {
                    await MainActor.run { [weak self] in
                        guard let self, self.generation == activeGen else { return }
                        self.endBackgroundWork()
                    }
                    return
                }
                Self.persistVerificationResult(planResult)
                let bytes = CohereNanoModelStore.bytesOnDisk(at: CohereNanoModelStore.directory)
                await MainActor.run { [weak self] in
                    guard let self, self.generation == activeGen else { return }
                    self.applyVerificationResult(
                        planResult,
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
                let partialSize = BackgroundModelDownloadService.shared.savedPartialBytes(for: .cohereNano)
                let hasResumable = BackgroundModelDownloadService.shared.hasResumableDownload(for: .cohereNano)
                let validPartialBytes = (partialSize > 0 && partialSize <= totalExpected) ? partialSize : 0
                let legacyExists = CohereNanoModelStore.hasLegacyInstall()
                let wasBackgroundExpired = self?.backgroundExpiredLock.withLock { $0 } ?? false
                await MainActor.run { [weak self] in
                    guard let self, self.generation == activeGen else { return }
                    let appNotActive = UIApplication.shared.applicationState != .active
                    let isInterruptibleTransferError: Bool = {
                        if let installError = error as? CohereNanoInstaller.InstallError {
                            if case .downloadInterrupted = installError { return true }
                            return false
                        }
                        return error is URLError
                    }()
                    self.partialDownloadBytes = validPartialBytes
                    self.hasPartialDownload = validPartialBytes > 0 || hasResumable
                    self.hasLegacyInstall = legacyExists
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
        BackgroundModelDownloadService.shared.cancel(kind: .cohereNano, discardPartial: true)
        endBackgroundWork()
        isPausedForBackground = false
        hasPartialDownload = false
        partialDownloadBytes = 0
        state = .notInstalled
        onDownloadCompleted?(false)

        pendingCleanupTask = Task.detached(priority: .utility) { [weak self] in
            await previousCleanup?.value
            _ = await previousTask?.value
            CohereNanoInstaller.removePartial()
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
            BackgroundModelDownloadService.shared.discardResumeData(for: .cohereNano)
            CohereNanoInstaller.removePartial()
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
        BackgroundModelDownloadService.shared.cancel(kind: .cohereNano, discardPartial: true)
        endBackgroundWork()
        sharedDefaults.removeObject(forKey: Self.aneWarmedSHAKey)
        CohereNanoModelStore.clearANEPlanVerification()
        CohereNanoModelStore.clearKeyboardRuntimeWarmup()
        isKeyboardRuntimeWarmed = false
        isKeyboardWarmupInProgress = false
        hasResolvedStatus = true
        aneWarmupFailedToken = nil
        CohereNanoLoadGuard().reset()
        wasKeyboardLoadInterrupted = false
        keyboardLoadDiagnostic = nil
        hasPartialDownload = false
        partialDownloadBytes = 0
        isPausedForBackground = false
        hasLegacyInstall = false
        state = .notInstalled
        onDownloadCompleted?(false)
        CompanionPronunciationWarmup.shared.reset()

        pendingCleanupTask = Task.detached(priority: .utility) { [weak self] in
            await previousCleanup?.value
            _ = await previousTask?.value
            _ = CohereNanoInstaller.remove()
            await MainActor.run { [weak self] in
                guard let self, self.generation == activeGen else { return }
                self.pendingCleanupTask = nil
            }
        }
    }

    func removeLegacyModel() {
        guard downloadTask == nil else { return }
        generation &+= 1
        let activeGen = generation
        statusCheckTask?.cancel()
        statusCheckTask = nil
        hasLegacyInstall = false
        let previousCleanup = pendingCleanupTask
        pendingCleanupTask = Task.detached(priority: .utility) { [weak self] in
            await previousCleanup?.value
            _ = CohereNanoInstaller.removeLegacyOnly()
            await MainActor.run { [weak self] in
                guard let self, self.generation == activeGen else { return }
                self.pendingCleanupTask = nil
                self.refreshStatus()
            }
        }
    }

    func refreshAppleSpeechStatus(languageCode: String) {
        lastActiveAppleSpeechLanguage = languageCode
        if appleSpeechPrepareTasks[languageCode] != nil {
            appleSpeechStatuses[languageCode] = .downloading(languageCode: languageCode)
            return
        }
        appleSpeechCheckTasks[languageCode]?.cancel()
        appleSpeechStatuses[languageCode] = .checking(languageCode: languageCode)
        appleSpeechCheckTasks[languageCode] = Task { [weak self] in
            let asset = await AppleOnDeviceTranscriber.assetStatus(languageCode: languageCode)
            guard let self, !Task.isCancelled else { return }
            self.appleSpeechCheckTasks[languageCode] = nil
            // Do not overwrite an in-flight download that started while checking.
            guard self.appleSpeechPrepareTasks[languageCode] == nil else { return }
            switch asset {
            case .installed:
                self.appleSpeechStatuses[languageCode] = .ready(languageCode: languageCode)
            case .downloading:
                self.appleSpeechStatuses[languageCode] = .downloading(languageCode: languageCode)
            case .notInstalled:
                self.appleSpeechStatuses[languageCode] = .needsDownload(languageCode: languageCode)
            case .unsupported:
                self.appleSpeechStatuses[languageCode] = .unsupported(languageCode: languageCode)
            }
        }
    }

    @discardableResult
    func prepareAppleSpeech(languageCode: String) async -> Bool {
        lastActiveAppleSpeechLanguage = languageCode
        if let existingTask = appleSpeechPrepareTasks[languageCode] {
            return await existingTask.value
        }
        appleSpeechCheckTasks[languageCode]?.cancel()
        appleSpeechCheckTasks[languageCode] = nil
        appleSpeechStatuses[languageCode] = .downloading(languageCode: languageCode)
        let task = Task { [weak self] () -> Bool in
            do {
                try await AppleOnDeviceTranscriber.prepareAssets(languageCode: languageCode)
                self?.appleSpeechStatuses[languageCode] = .ready(languageCode: languageCode)
                self?.appleSpeechPrepareTasks[languageCode] = nil
                return true
            } catch is CancellationError {
                self?.appleSpeechPrepareTasks[languageCode] = nil
                self?.refreshAppleSpeechStatus(languageCode: languageCode)
                return false
            } catch {
                self?.appleSpeechPrepareTasks[languageCode] = nil
                self?.appleSpeechStatuses[languageCode] = .failed(
                    languageCode: languageCode,
                    message: error.localizedDescription
                )
                return false
            }
        }
        appleSpeechPrepareTasks[languageCode] = task
        return await task.value
    }
}

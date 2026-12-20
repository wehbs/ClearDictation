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
    private static let aneWarmedSHAKey = "cleardictation.cohereNano.aneWarmedSHA"

    private(set) var state: State = .notInstalled
    private(set) var hasResolvedStatus = false
    private(set) var isKeyboardRuntimeWarmed = false
    private(set) var isKeyboardWarmupInProgress = false
    private(set) var wasKeyboardLoadInterrupted = false
    private(set) var keyboardLoadDiagnostic: String?
    private(set) var hasPartialDownload = false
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
    @ObservationIgnored private var aneWarmupFailedToken: String?
    @ObservationIgnored private let backgroundTaskLock = OSAllocatedUnfairLock<UIBackgroundTaskIdentifier>(initialState: .invalid)
    @ObservationIgnored private let sharedDefaults: UserDefaults =
        UserDefaults(suiteName: ClearDictationConstants.appGroupID) ?? .standard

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
        let active = !warmed && CohereNanoModelStore.isKeyboardWarmupInProgress()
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

        statusCheckTask?.cancel()
        statusCheckTask = Task.detached(priority: .utility) { [weak self] in
            let installed = CohereNanoModelStore.installed()
            guard !Task.isCancelled else { return }
            let bytes = installed != nil
                ? CohereNanoModelStore.bytesOnDisk(at: CohereNanoModelStore.directory)
                : 0
            let anePlanVerified = CohereNanoModelStore.isANEPlanVerified()
            let partialSize = CohereNanoModelStore.fileSize(of: CohereNanoInstaller.partialURL()) ?? 0
            await MainActor.run { [weak self] in
                guard let self, self.generation == activeGen, self.downloadTask == nil else { return }
                self.statusCheckTask = nil
                self.hasResolvedStatus = true
                self.refreshKeyboardWarmupStatus()
                self.hasPartialDownload = (installed == nil) && partialSize > 0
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
        let lock = backgroundTaskLock
        let newID = UIApplication.shared.beginBackgroundTask(withName: name) {
            // End the background assertion synchronously inside the expiration handler before returning.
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

    private func endBackgroundWork() {
        let activeID = backgroundTaskLock.withLock { current -> UIBackgroundTaskIdentifier in
            let id = current
            current = .invalid
            return id
        }
        guard activeID != .invalid else { return }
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
            // compiling a duplicate 349 MB E5RT cache inside the companion app's own sandbox
            // (which the keyboard extension's separate sandbox cannot read and which would
            // contend on `aned` if the user opens Scratchpad immediately).
            let aneVerified: Bool
            if !Task.isCancelled {
                aneVerified = await Self.plansNeuralEngine(installed.encoder)
            } else {
                aneVerified = false
            }
            if aneVerified {
                CohereNanoModelStore.markANEPlanVerified()
            }
            guard !Task.isCancelled else {
                await MainActor.run { [weak self] in
                    guard let self, self.generation == activeGen else { return }
                    self.endBackgroundWork()
                }
                return
            }
            let bytes = CohereNanoModelStore.bytesOnDisk(at: CohereNanoModelStore.directory)
            await MainActor.run { [weak self] in
                guard let self, self.generation == activeGen else { return }
                let expectedToken = CohereNanoModelStore.aneVerificationToken()
                if aneVerified {
                    self.sharedDefaults.set(expectedToken, forKey: Self.aneWarmedSHAKey)
                    self.aneWarmupFailedToken = nil
                    CohereNanoLoadGuard().reset()
                    self.wasKeyboardLoadInterrupted = false
                    self.keyboardLoadDiagnostic = nil
                } else {
                    self.aneWarmupFailedToken = expectedToken
                }
                self.downloadTask = nil
                self.endBackgroundWork()
                self.hasResolvedStatus = true
                self.refreshKeyboardWarmupStatus()
                self.state = .ready(bytesOnDisk: bytes, aneWarmed: aneVerified)
            }
        }
    }

    func startDownload() {
        guard downloadTask == nil else { return }
        if case .ready = state {
            refreshStatus()
            return
        }

        statusCheckTask?.cancel()
        statusCheckTask = nil
        let priorCleanup = pendingCleanupTask
        generation &+= 1
        let activeGen = generation
        let totalExpected = CohereNanoModelStore.release.bytes
        hasResolvedStatus = true
        state = .downloading(received: 0, total: totalExpected)
        beginBackgroundWork(name: "ClearDictation.CohereNanoInstall")

        let onProgress: @Sendable (Int64, Int64) -> Void = { [weak self] received, total in
            Task { @MainActor [weak self] in
                guard let self,
                      self.generation == activeGen,
                      case .downloading(let prev, _) = self.state,
                      received >= prev else { return }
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
                        try await CohereNanoInstaller.fetchArchive(
                            to: partialURL,
                            progress: onProgress
                        )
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
                let aneVerified: Bool
                if !Task.isCancelled {
                    aneVerified = await Self.plansNeuralEngine(installed.encoder)
                } else {
                    aneVerified = false
                }
                if aneVerified {
                    CohereNanoModelStore.markANEPlanVerified()
                }
                guard !Task.isCancelled else {
                    await MainActor.run { [weak self] in
                        guard let self, self.generation == activeGen else { return }
                        self.endBackgroundWork()
                    }
                    return
                }
                let bytes = CohereNanoModelStore.bytesOnDisk(at: CohereNanoModelStore.directory)
                await MainActor.run { [weak self] in
                    guard let self, self.generation == activeGen else { return }
                    let expectedToken = CohereNanoModelStore.aneVerificationToken()
                    if aneVerified {
                        self.sharedDefaults.set(expectedToken, forKey: Self.aneWarmedSHAKey)
                        self.aneWarmupFailedToken = nil
                        CohereNanoLoadGuard().reset()
                        self.wasKeyboardLoadInterrupted = false
                        self.keyboardLoadDiagnostic = nil
                    } else {
                        self.aneWarmupFailedToken = expectedToken
                    }
                    self.hasPartialDownload = false
                    self.downloadTask = nil
                    self.endBackgroundWork()
                    self.hasResolvedStatus = true
                    self.refreshKeyboardWarmupStatus()
                    self.state = .ready(bytesOnDisk: bytes, aneWarmed: aneVerified)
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
                let partialExists = (CohereNanoModelStore.fileSize(of: CohereNanoInstaller.partialURL()) ?? 0) > 0
                await MainActor.run { [weak self] in
                    guard let self, self.generation == activeGen else { return }
                    self.hasPartialDownload = partialExists
                    self.downloadTask = nil
                    self.endBackgroundWork()
                    self.state = .failed(message)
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
        endBackgroundWork()
        hasPartialDownload = false
        state = .notInstalled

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
        if case .failed = state {
            state = .notInstalled
        }
        let previousCleanup = pendingCleanupTask
        pendingCleanupTask = Task.detached(priority: .utility) { [weak self] in
            await previousCleanup?.value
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
        state = .notInstalled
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

    nonisolated private static func plansNeuralEngine(_ encoderURL: URL) async -> Bool {
        let config = MLModelConfiguration()
        config.computeUnits = .cpuAndNeuralEngine
        guard let plan = try? await MLComputePlan.load(contentsOf: encoderURL, configuration: config),
              case .program(let program) = plan.modelStructure else {
            return false
        }
        var neural = 0.0
        var total = 0.0
        func walk(_ block: MLModelStructure.Program.Block) {
            for operation in block.operations {
                let weight = plan.estimatedCost(of: operation)?.weight ?? 0
                total += weight
                if case .neuralEngine = plan.deviceUsage(for: operation)?.preferred {
                    neural += weight
                }
                for sub in operation.blocks {
                    walk(sub)
                }
            }
        }
        for (_, function) in program.functions {
            walk(function.block)
        }
        return total > 0 && neural >= total * 0.5
    }
}

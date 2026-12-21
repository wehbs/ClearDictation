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

    static let shared = LocalCleanupDownloadManager()
    private static let aneWarmedTokenKey = "cleardictation.localCleanup.aneWarmedToken"
    private static let aneVerificationFailedMessage =
        "Clear Local could not verify 100% Neural Engine execution on this device."

    private(set) var state: State = .notInstalled
    private(set) var hasResolvedStatus = false
    private(set) var wasKeyboardLoadInterrupted = false
    private(set) var keyboardLoadDiagnostic: String?
    private(set) var hasPartialDownload = false
    private(set) var hasInstalledFiles = false
    private(set) var isKeyboardRuntimeWarmed = false

    @ObservationIgnored private var downloadTask: Task<Void, Never>?
    @ObservationIgnored private var pendingCleanupTask: Task<Void, Never>?
    @ObservationIgnored private var statusCheckTask: Task<Void, Never>?
    @ObservationIgnored private var generation: UInt64 = 0
    @ObservationIgnored private var aneWarmupFailedToken: String?
    @ObservationIgnored private let backgroundTaskLock = OSAllocatedUnfairLock<UIBackgroundTaskIdentifier>(initialState: .invalid)
    @ObservationIgnored private let sharedDefaults: UserDefaults =
        UserDefaults(suiteName: ClearDictationConstants.appGroupID) ?? .standard

    init() {
        refreshStatus()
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
        let warmedToken = sharedDefaults.string(forKey: Self.aneWarmedTokenKey)
        let failedToken = aneWarmupFailedToken

        statusCheckTask?.cancel()
        statusCheckTask = Task.detached(priority: .utility) { [weak self] in
            let installed = LocalCleanupModelStore.installed()
            guard !Task.isCancelled else { return }
            let bytes = installed != nil
                ? CohereNanoModelStore.bytesOnDisk(at: LocalCleanupModelStore.directory)
                : 0
            let anePlanVerified = installed.map { LocalCleanupModelStore.isANEPlanVerified(for: $0.marker) } ?? false
            let partialSize = CohereNanoModelStore.fileSize(of: LocalCleanupInstaller.partialURL()) ?? 0
            await MainActor.run { [weak self] in
                guard let self, self.generation == activeGen, self.downloadTask == nil else { return }
                self.statusCheckTask = nil
                self.hasResolvedStatus = true
                self.hasPartialDownload = (installed == nil) && partialSize > 0
                self.hasInstalledFiles = installed != nil
                if let installed {
                    let expectedToken = LocalCleanupModelStore.aneVerificationToken(for: installed.marker)
                    if warmedToken == expectedToken && anePlanVerified {
                        self.state = .ready(bytesOnDisk: bytes, aneWarmed: true)
                    } else if failedToken == expectedToken {
                        self.state = .failed(Self.aneVerificationFailedMessage)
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
        LocalCleanupModelStore.makeLoadGuard().reset()
        wasKeyboardLoadInterrupted = false
        keyboardLoadDiagnostic = nil
        aneWarmupFailedToken = nil
        refreshStatus()
    }

    func startDownload() {
        guard downloadTask == nil else { return }
        if case .ready = state {
            refreshStatus()
            return
        }
        guard isDownloadConfigured else {
            state = .failed(LocalCleanupInstaller.InstallError.releaseNotConfigured.localizedDescription)
            return
        }

        statusCheckTask?.cancel()
        statusCheckTask = nil
        let priorCleanup = pendingCleanupTask
        generation &+= 1
        let activeGen = generation
        let totalExpected = LocalCleanupModelStore.release.bytes
        hasResolvedStatus = true
        state = .downloading(received: 0, total: totalExpected)
        beginBackgroundWork(name: "ClearDictation.LocalCleanupInstall")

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
            await priorCleanup?.value
            do {
                try Task.checkCancellation()
                try await LocalCleanupInstaller.install(
                    fetch: { partialURL in
                        try await LocalCleanupInstaller.fetchArchive(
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
                guard let installed = LocalCleanupModelStore.installed() else {
                    throw LocalCleanupInstaller.InstallError.invalidBundle
                }

                await MainActor.run { [weak self] in
                    guard let self, self.generation == activeGen else { return }
                    self.state = .warmingNeuralEngine
                }
                let expectsPrefill = LocalCleanupModelStore.metadataDeclaresPrefillChunk(at: installed.metadata)
                let aneVerified: Bool = Task.isCancelled
                    ? false
                    : await Self.plansNeuralEngine(installed.model, expectsPrefill: expectsPrefill)
                if aneVerified {
                    LocalCleanupModelStore.markANEPlanVerified(for: installed.marker)
                } else {
                    LocalCleanupModelStore.clearANEPlanVerification()
                    LocalCleanupModelStore.clearKeyboardRuntimeWarmup()
                }
                guard !Task.isCancelled else {
                    await MainActor.run { [weak self] in
                        guard let self, self.generation == activeGen else { return }
                        self.endBackgroundWork()
                    }
                    return
                }
                let bytes = CohereNanoModelStore.bytesOnDisk(at: LocalCleanupModelStore.directory)
                await MainActor.run { [weak self] in
                    guard let self, self.generation == activeGen else { return }
                    let expectedToken = LocalCleanupModelStore.aneVerificationToken(for: installed.marker)
                    self.hasInstalledFiles = true
                    if aneVerified {
                        self.sharedDefaults.set(expectedToken, forKey: Self.aneWarmedTokenKey)
                        self.aneWarmupFailedToken = nil
                        LocalCleanupModelStore.makeLoadGuard().reset()
                        self.wasKeyboardLoadInterrupted = false
                        self.keyboardLoadDiagnostic = nil
                        self.state = .ready(bytesOnDisk: bytes, aneWarmed: true)
                    } else {
                        self.sharedDefaults.removeObject(forKey: Self.aneWarmedTokenKey)
                        self.aneWarmupFailedToken = expectedToken
                        self.state = .failed(Self.aneVerificationFailedMessage)
                    }
                    self.hasPartialDownload = false
                    self.downloadTask = nil
                    self.endBackgroundWork()
                    self.hasResolvedStatus = true
                    self.refreshKeyboardWarmupStatus()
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
                let partialExists = (CohereNanoModelStore.fileSize(of: LocalCleanupInstaller.partialURL()) ?? 0) > 0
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
        hasInstalledFiles = false
        isKeyboardRuntimeWarmed = false
        state = .notInstalled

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
        if case .failed = state {
            state = .notInstalled
        }
        let previousCleanup = pendingCleanupTask
        pendingCleanupTask = Task.detached(priority: .utility) { [weak self] in
            await previousCleanup?.value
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
        endBackgroundWork()
        sharedDefaults.removeObject(forKey: Self.aneWarmedTokenKey)
        LocalCleanupModelStore.clearANEPlanVerification()
        LocalCleanupModelStore.clearKeyboardRuntimeWarmup()
        hasResolvedStatus = true
        aneWarmupFailedToken = nil
        LocalCleanupModelStore.makeLoadGuard().reset()
        wasKeyboardLoadInterrupted = false
        keyboardLoadDiagnostic = nil
        hasPartialDownload = false
        hasInstalledFiles = false
        isKeyboardRuntimeWarmed = false
        state = .notInstalled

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
            let aneVerified: Bool = Task.isCancelled
                ? false
                : await Self.plansNeuralEngine(installed.model, expectsPrefill: expectsPrefill)
            if aneVerified {
                LocalCleanupModelStore.markANEPlanVerified(for: installed.marker)
            } else {
                LocalCleanupModelStore.clearANEPlanVerification()
                LocalCleanupModelStore.clearKeyboardRuntimeWarmup()
            }
            guard !Task.isCancelled else {
                await MainActor.run { [weak self] in
                    guard let self, self.generation == activeGen else { return }
                    self.endBackgroundWork()
                }
                return
            }
            let bytes = CohereNanoModelStore.bytesOnDisk(at: LocalCleanupModelStore.directory)
            await MainActor.run { [weak self] in
                guard let self, self.generation == activeGen else { return }
                let expectedToken = LocalCleanupModelStore.aneVerificationToken(for: installed.marker)
                self.hasInstalledFiles = true
                if aneVerified {
                    self.sharedDefaults.set(expectedToken, forKey: Self.aneWarmedTokenKey)
                    self.aneWarmupFailedToken = nil
                    LocalCleanupModelStore.makeLoadGuard().reset()
                    self.wasKeyboardLoadInterrupted = false
                    self.keyboardLoadDiagnostic = nil
                    self.state = .ready(bytesOnDisk: bytes, aneWarmed: true)
                } else {
                    self.sharedDefaults.removeObject(forKey: Self.aneWarmedTokenKey)
                    self.aneWarmupFailedToken = expectedToken
                    self.state = .failed(Self.aneVerificationFailedMessage)
                }
                self.downloadTask = nil
                self.endBackgroundWork()
                self.hasResolvedStatus = true
                self.refreshKeyboardWarmupStatus()
            }
        }
    }

    private func beginBackgroundWork(name: String) {
        endBackgroundWork()
        UIApplication.shared.isIdleTimerDisabled = true
        let lock = backgroundTaskLock
        let newID = UIApplication.shared.beginBackgroundTask(withName: name) {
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
        UIApplication.shared.isIdleTimerDisabled = false
        let activeID = backgroundTaskLock.withLock { current -> UIBackgroundTaskIdentifier in
            let id = current
            current = .invalid
            return id
        }
        guard activeID != .invalid else { return }
        UIApplication.shared.endBackgroundTask(activeID)
    }

    nonisolated private static func plansNeuralEngine(
        _ modelURL: URL,
        expectsPrefill: Bool
    ) async -> Bool {
        func verifyProgram(
            plan: MLComputePlan,
            program: MLModelStructure.Program,
            functionName: String?
        ) -> Bool {
            let targetFunctions: [MLModelStructure.Program.Function]
            if let functionName {
                guard let fn = program.functions[functionName] else { return false }
                targetFunctions = [fn]
            } else {
                guard !program.functions.isEmpty else { return false }
                targetFunctions = Array(program.functions.values)
            }

            var executableOps = 0
            var allOnANE = true
            func walk(_ block: MLModelStructure.Program.Block) {
                for operation in block.operations {
                    let opName = operation.operatorName
                    if opName != "const" && !opName.contains("constexpr") {
                        executableOps += 1
                        if case .neuralEngine = plan.deviceUsage(for: operation)?.preferred {
                            // Planned strictly on Neural Engine.
                        } else {
                            allOnANE = false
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
            return executableOps > 0 && allOnANE
        }

        func checkPlan(functionName: String?) async -> (passed: Bool, functionNames: Set<String>) {
            let config = MLModelConfiguration()
            config.computeUnits = .cpuAndNeuralEngine
            if let functionName {
                config.functionName = functionName
            }
            guard let plan = try? await MLComputePlan.load(contentsOf: modelURL, configuration: config),
                  case .program(let program) = plan.modelStructure else {
                return (false, [])
            }
            let names = Set(program.functions.keys)
            let passed = verifyProgram(plan: plan, program: program, functionName: functionName)
            return (passed, names)
        }

        let baseConfig = MLModelConfiguration()
        baseConfig.computeUnits = .cpuAndNeuralEngine
        if let basePlan = try? await MLComputePlan.load(contentsOf: modelURL, configuration: baseConfig),
           case .program(let baseProgram) = basePlan.modelStructure {
            let names = Set(baseProgram.functions.keys)
            if names.contains("decode") {
                guard await checkPlan(functionName: "decode").passed else { return false }
                if expectsPrefill || names.contains("prefill") {
                    return await checkPlan(functionName: "prefill").passed
                }
                return true
            }
            if expectsPrefill {
                return false
            }
            return verifyProgram(plan: basePlan, program: baseProgram, functionName: nil)
        }

        // Multi-function bundle without a default function: inspect `decode` (and `prefill` if expected/present).
        let decodeResult = await checkPlan(functionName: "decode")
        guard decodeResult.passed else { return false }
        if expectsPrefill || decodeResult.functionNames.contains("prefill") {
            return await checkPlan(functionName: "prefill").passed
        }
        return true
    }
}

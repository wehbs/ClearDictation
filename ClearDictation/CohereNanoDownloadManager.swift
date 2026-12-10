import ClearDictationKit
import CoreML
import Foundation
import Observation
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
    private(set) var wasKeyboardLoadInterrupted = false
    private(set) var keyboardLoadDiagnostic: String?
    private(set) var appleSpeechStatus: AppleSpeechStatus = .checking(languageCode: "en")

    @ObservationIgnored private var downloadTask: Task<Void, Never>?
    @ObservationIgnored private var statusCheckTask: Task<Void, Never>?
    @ObservationIgnored private var appleSpeechTask: Task<Void, Never>?
    @ObservationIgnored private var generation: UInt64 = 0
    @ObservationIgnored private var aneWarmupFailedSHA: String?
    @ObservationIgnored private var backgroundTaskID: UIBackgroundTaskIdentifier = .invalid
    @ObservationIgnored private let sharedDefaults: UserDefaults =
        UserDefaults(suiteName: ClearDictationConstants.appGroupID) ?? .standard

    init() {
        refreshStatus()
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
        let guardStore = CohereNanoLoadGuard()
        wasKeyboardLoadInterrupted = guardStore.lastLoadWasInterrupted
        keyboardLoadDiagnostic = guardStore.lastDiagnostic
        guard downloadTask == nil else { return }
        let activeGen = generation
        let warmedSHA = sharedDefaults.string(forKey: Self.aneWarmedSHAKey)
        let failedSHA = aneWarmupFailedSHA

        statusCheckTask?.cancel()
        statusCheckTask = Task.detached(priority: .utility) { [weak self] in
            let installed = CohereNanoModelStore.installed()
            guard !Task.isCancelled else { return }
            let bytes = installed != nil
                ? CohereNanoModelStore.bytesOnDisk(at: CohereNanoModelStore.directory)
                : 0
            let anePlanVerified = CohereNanoModelStore.isANEPlanVerified()
            await MainActor.run { [weak self] in
                guard let self, self.generation == activeGen, self.downloadTask == nil else { return }
                self.statusCheckTask = nil
                if let installed {
                    let releaseSHA = CohereNanoModelStore.release.sha256
                    if warmedSHA == releaseSHA && anePlanVerified {
                        self.state = .ready(bytesOnDisk: bytes, aneWarmed: true)
                    } else if failedSHA == releaseSHA {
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
        aneWarmupFailedSHA = nil
        refreshStatus()
    }

    private func beginBackgroundWork(name: String) {
        endBackgroundWork()
        backgroundTaskID = UIApplication.shared.beginBackgroundTask(withName: name) { [weak self] in
            Task { @MainActor [weak self] in
                self?.endBackgroundWork()
            }
        }
    }

    private func endBackgroundWork() {
        guard backgroundTaskID != .invalid else { return }
        let id = backgroundTaskID
        backgroundTaskID = .invalid
        UIApplication.shared.endBackgroundTask(id)
    }

    private func warmNeuralEngineInApp(installed: CohereNanoModelStore.Installed) {
        guard downloadTask == nil else { return }
        generation &+= 1
        let activeGen = generation
        state = .warmingNeuralEngine
        beginBackgroundWork(name: "ClearDictation.CohereNanoWarmup")

        downloadTask = Task.detached(priority: .utility) { [weak self] in
            // Load once in the full companion app to populate Apple's `aned` plan cache and verify
            // Neural Engine execution so the keyboard extension never has to double-load.
            let warmed: Bool = autoreleasepool {
                do {
                    _ = try CohereNanoRuntime(installed: installed)
                    return true
                } catch {
                    return false
                }
            }
            if warmed, !Task.isCancelled, await Self.plansNeuralEngine(installed.encoder) {
                CohereNanoModelStore.markANEPlanVerified()
            }
            guard !Task.isCancelled else {
                await MainActor.run { [weak self] in self?.endBackgroundWork() }
                return
            }
            let bytes = CohereNanoModelStore.bytesOnDisk(at: CohereNanoModelStore.directory)
            await MainActor.run { [weak self] in
                guard let self, self.generation == activeGen else { return }
                let releaseSHA = CohereNanoModelStore.release.sha256
                if warmed {
                    self.sharedDefaults.set(releaseSHA, forKey: Self.aneWarmedSHAKey)
                    self.aneWarmupFailedSHA = nil
                } else {
                    self.aneWarmupFailedSHA = releaseSHA
                }
                CohereNanoLoadGuard().reset()
                self.wasKeyboardLoadInterrupted = false
                self.keyboardLoadDiagnostic = nil
                self.downloadTask = nil
                self.endBackgroundWork()
                self.state = .ready(bytesOnDisk: bytes, aneWarmed: warmed)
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
        generation &+= 1
        let activeGen = generation
        let totalExpected = CohereNanoModelStore.release.bytes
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

        downloadTask = Task.detached(priority: .utility) { [weak self] in
            do {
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
                    await MainActor.run { [weak self] in self?.endBackgroundWork() }
                    return
                }
                guard let installed = CohereNanoModelStore.installed() else {
                    throw CohereNanoInstaller.InstallError.invalidBundle
                }

                await MainActor.run { [weak self] in
                    guard let self, self.generation == activeGen else { return }
                    self.state = .warmingNeuralEngine
                }
                let warmed: Bool = autoreleasepool {
                    do {
                        _ = try CohereNanoRuntime(installed: installed)
                        return true
                    } catch {
                        return false
                    }
                }
                if warmed, !Task.isCancelled, await Self.plansNeuralEngine(installed.encoder) {
                    CohereNanoModelStore.markANEPlanVerified()
                }
                guard !Task.isCancelled else {
                    await MainActor.run { [weak self] in self?.endBackgroundWork() }
                    return
                }
                let bytes = CohereNanoModelStore.bytesOnDisk(at: CohereNanoModelStore.directory)
                await MainActor.run { [weak self] in
                    guard let self, self.generation == activeGen else { return }
                    let releaseSHA = CohereNanoModelStore.release.sha256
                    if warmed {
                        self.sharedDefaults.set(releaseSHA, forKey: Self.aneWarmedSHAKey)
                        self.aneWarmupFailedSHA = nil
                    } else {
                        self.aneWarmupFailedSHA = releaseSHA
                    }
                    CohereNanoLoadGuard().reset()
                    self.wasKeyboardLoadInterrupted = false
                    self.keyboardLoadDiagnostic = nil
                    self.downloadTask = nil
                    self.endBackgroundWork()
                    self.state = .ready(bytesOnDisk: bytes, aneWarmed: warmed)
                }
            } catch {
                guard !Task.isCancelled, !(error is CancellationError) else {
                    await MainActor.run { [weak self] in self?.endBackgroundWork() }
                    return
                }
                let message = error.localizedDescription
                await MainActor.run { [weak self] in
                    guard let self, self.generation == activeGen else { return }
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
        downloadTask = nil
        statusCheckTask?.cancel()
        statusCheckTask = nil
        previousTask?.cancel()
        endBackgroundWork()
        state = .notInstalled

        downloadTask = Task.detached(priority: .utility) { [weak self] in
            // Wait for any in-flight installer/unpack task to exit before touching partial/staging files.
            _ = await previousTask?.value
            CohereNanoInstaller.removePartial()
            await MainActor.run { [weak self] in
                guard let self, self.generation == activeGen else { return }
                self.downloadTask = nil
                self.refreshStatus()
            }
        }
    }

    func removeModel() {
        generation &+= 1
        let activeGen = generation
        let previousTask = downloadTask
        downloadTask = nil
        statusCheckTask?.cancel()
        statusCheckTask = nil
        previousTask?.cancel()
        endBackgroundWork()
        sharedDefaults.removeObject(forKey: Self.aneWarmedSHAKey)
        CohereNanoModelStore.clearANEPlanVerification()
        aneWarmupFailedSHA = nil
        CohereNanoLoadGuard().reset()
        wasKeyboardLoadInterrupted = false
        keyboardLoadDiagnostic = nil
        state = .notInstalled

        downloadTask = Task.detached(priority: .utility) { [weak self] in
            _ = await previousTask?.value
            _ = CohereNanoInstaller.remove()
            await MainActor.run { [weak self] in
                guard let self, self.generation == activeGen else { return }
                self.downloadTask = nil
            }
        }
    }

    func refreshAppleSpeechStatus(languageCode: String) {
        if case .downloading(let active) = appleSpeechStatus, active == languageCode {
            return
        }
        appleSpeechTask?.cancel()
        appleSpeechStatus = .checking(languageCode: languageCode)
        appleSpeechTask = Task { [weak self] in
            let asset = await AppleOnDeviceTranscriber.assetStatus(languageCode: languageCode)
            guard let self, !Task.isCancelled else { return }
            switch asset {
            case .installed:
                self.appleSpeechStatus = .ready(languageCode: languageCode)
            case .downloading:
                self.appleSpeechStatus = .downloading(languageCode: languageCode)
            case .notInstalled:
                self.appleSpeechStatus = .needsDownload(languageCode: languageCode)
            case .unsupported:
                self.appleSpeechStatus = .unsupported(languageCode: languageCode)
            }
        }
    }

    @discardableResult
    func prepareAppleSpeech(languageCode: String) async -> Bool {
        if case .downloading(let active) = appleSpeechStatus, active == languageCode {
            return false
        }
        appleSpeechTask?.cancel()
        appleSpeechTask = nil
        appleSpeechStatus = .downloading(languageCode: languageCode)
        do {
            try await AppleOnDeviceTranscriber.prepareAssets(languageCode: languageCode)
            appleSpeechStatus = .ready(languageCode: languageCode)
            return true
        } catch is CancellationError {
            refreshAppleSpeechStatus(languageCode: languageCode)
            return false
        } catch {
            appleSpeechStatus = .failed(languageCode: languageCode, message: error.localizedDescription)
            return false
        }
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

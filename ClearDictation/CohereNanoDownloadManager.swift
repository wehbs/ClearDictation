import ClearDictationKit
import Foundation
import Observation

@MainActor
@Observable
final class CohereNanoDownloadManager {
    enum State: Equatable {
        case notInstalled
        case downloading(received: Int64, total: Int64)
        case preparing
        case warmingNeuralEngine
        case ready(bytesOnDisk: Int64)
        case failed(String)
    }

    static let shared = CohereNanoDownloadManager()
    private static let aneWarmedSHAKey = "cleardictation.cohereNano.aneWarmedSHA"

    private(set) var state: State = .notInstalled
    private(set) var appleSpeechPreparing = false
    private(set) var appleSpeechStatusMessage: String?

    @ObservationIgnored private var downloadTask: Task<Void, Never>?
    @ObservationIgnored private var generation: UInt64 = 0

    private var sharedDefaults: UserDefaults {
        UserDefaults(suiteName: ClearDictationConstants.appGroupID) ?? .standard
    }

    init() {
        refreshStatus()
    }

    var isInstalled: Bool {
        if case .ready = state { return true }
        return CohereNanoModelStore.isInstalled()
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
        guard downloadTask == nil else { return }
        if let installed = CohereNanoModelStore.installed() {
            let warmedSHA = sharedDefaults.string(forKey: Self.aneWarmedSHAKey)
            if warmedSHA != CohereNanoModelStore.release.sha256 {
                warmNeuralEngineInApp(installed: installed)
            } else {
                let bytes = CohereNanoModelStore.bytesOnDisk(at: CohereNanoModelStore.directory)
                state = .ready(bytesOnDisk: bytes)
            }
        } else if case .failed = state {
            // Preserve visible failure message until user retries or dismisses.
        } else {
            state = .notInstalled
        }
    }

    private func warmNeuralEngineInApp(installed: CohereNanoModelStore.Installed) {
        guard downloadTask == nil else { return }
        generation &+= 1
        let activeGen = generation
        state = .warmingNeuralEngine

        downloadTask = Task.detached(priority: .utility) { [weak self] in
            // Load once in the full companion app to populate Apple's `aned` plan cache, then release.
            let warmed: Bool
            do {
                _ = try CohereNanoRuntime(installed: installed)
                warmed = true
            } catch {
                warmed = false
            }
            guard !Task.isCancelled else { return }
            let bytes = CohereNanoModelStore.bytesOnDisk(at: CohereNanoModelStore.directory)
            await MainActor.run { [weak self] in
                guard let self, self.generation == activeGen else { return }
                if warmed {
                    self.sharedDefaults.set(CohereNanoModelStore.release.sha256, forKey: Self.aneWarmedSHAKey)
                }
                CohereNanoLoadGuard().reset()
                self.downloadTask = nil
                self.state = .ready(bytesOnDisk: bytes)
            }
        }
    }

    func startDownload() {
        guard downloadTask == nil else { return }
        if CohereNanoModelStore.isInstalled() {
            refreshStatus()
            return
        }

        generation &+= 1
        let activeGen = generation
        let totalExpected = CohereNanoModelStore.release.bytes
        state = .downloading(received: 0, total: totalExpected)

        let onProgress: @Sendable (Int64, Int64) -> Void = { [weak self] received, total in
            Task { @MainActor [weak self] in
                guard let self, self.generation == activeGen else { return }
                self.state = .downloading(received: received, total: total)
            }
        }
        let onPreparing: @Sendable () -> Void = { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.generation == activeGen else { return }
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
                guard !Task.isCancelled else { return }
                if let installed = CohereNanoModelStore.installed() {
                    await MainActor.run { [weak self] in
                        guard let self, self.generation == activeGen else { return }
                        self.state = .warmingNeuralEngine
                    }
                    let warmed: Bool
                    do {
                        _ = try CohereNanoRuntime(installed: installed)
                        warmed = true
                    } catch {
                        warmed = false
                    }
                    if warmed {
                        await MainActor.run { [weak self] in
                            self?.sharedDefaults.set(CohereNanoModelStore.release.sha256, forKey: Self.aneWarmedSHAKey)
                        }
                    }
                }
                guard !Task.isCancelled else { return }
                let bytes = CohereNanoModelStore.bytesOnDisk(at: CohereNanoModelStore.directory)
                await MainActor.run { [weak self] in
                    guard let self, self.generation == activeGen else { return }
                    CohereNanoLoadGuard().reset()
                    self.downloadTask = nil
                    self.state = .ready(bytesOnDisk: bytes)
                }
            } catch {
                guard !Task.isCancelled, !(error is CancellationError) else { return }
                let message = error.localizedDescription
                await MainActor.run { [weak self] in
                    guard let self, self.generation == activeGen else { return }
                    self.downloadTask = nil
                    self.state = .failed(message)
                }
            }
        }
    }

    func cancelDownload() {
        generation &+= 1
        downloadTask?.cancel()
        downloadTask = nil
        CohereNanoInstaller.removePartial()
        refreshStatus()
    }

    func removeModel() {
        generation &+= 1
        downloadTask?.cancel()
        downloadTask = nil
        _ = CohereNanoInstaller.remove()
        sharedDefaults.removeObject(forKey: Self.aneWarmedSHAKey)
        state = .notInstalled
    }

    func prepareAppleSpeech(languageCode: String) async {
        guard !appleSpeechPreparing else { return }
        appleSpeechPreparing = true
        appleSpeechStatusMessage = nil
        do {
            try await AppleOnDeviceTranscriber.prepareAssets(languageCode: languageCode)
            appleSpeechStatusMessage = "Apple Speech on-device asset ready"
        } catch {
            appleSpeechStatusMessage = error.localizedDescription
        }
        appleSpeechPreparing = false
    }
}

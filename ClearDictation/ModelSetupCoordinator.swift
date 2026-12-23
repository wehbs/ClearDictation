import ClearDictationKit
import Foundation
import Observation

@MainActor
protocol CohereDownloadControlling: AnyObject {
    var state: CohereNanoDownloadManager.State { get }
    var isInstalled: Bool { get }
    var isBusy: Bool { get }
    var isKeyboardHardwareEligible: Bool { get }
    var partialDownloadBytes: Int64 { get }
    var isPausedForBackground: Bool { get }
    var onReadyForNextDownload: (() -> Void)? { get set }
    var onDownloadCompleted: ((Bool) -> Void)? { get set }
    var onDownloadPausedForBackground: (() -> Void)? { get set }
    func startDownload()
    func cancelDownload()
    func resumeIfPausedForBackground()
}

@MainActor
protocol LocalCleanupDownloadControlling: AnyObject {
    var state: LocalCleanupDownloadManager.State { get }
    var isInstalled: Bool { get }
    var isBusy: Bool { get }
    var isKeyboardHardwareEligible: Bool { get }
    var isDownloadConfigured: Bool { get }
    var partialDownloadBytes: Int64 { get }
    var isPausedForBackground: Bool { get }
    var onDownloadCompleted: ((Bool) -> Void)? { get set }
    var onDownloadPausedForBackground: (() -> Void)? { get set }
    func startDownload()
    func cancelDownload()
    func resumeIfPausedForBackground()
}

extension CohereNanoDownloadManager: CohereDownloadControlling {}
extension LocalCleanupDownloadManager: LocalCleanupDownloadControlling {}

/// Coordinates on-device downloads (`Clear Speech` first, overlapping `Clear Cleanup`'s network
/// fetch once `Clear Speech` verifies when storage allows) across Onboarding, Home, and Settings
/// so one tap installs both cleanly, keeps a single combined progress stream + keyboard heartbeat,
/// and silently resumes background-interrupted transfers on foreground return.
@MainActor
@Observable
final class ModelSetupCoordinator {
    enum ModelRowStatus: Equatable {
        case installed
        case downloading(received: Int64, total: Int64)
        case preparing
        case queued
        case notInstalled(bytes: Int64)
        case failed(String)

        var isComplete: Bool {
            self == .installed
        }

        var isActive: Bool {
            switch self {
            case .downloading, .preparing, .queued:
                true
            default:
                false
            }
        }
    }

    struct CombinedProgress: Equatable {
        let receivedBytes: Int64
        let totalBytes: Int64
        let fraction: Double
        let phaseTitle: String
        let statusLabel: String?
        let isPausedForBackground: Bool

        var isPreparingOrVerifying: Bool {
            statusLabel != nil
        }
    }

    static let shared = ModelSetupCoordinator()

    /// Realistic one-time keyboard Neural Engine setup duration in seconds matching physical iPhone
    /// timings (`~12–15 s` Clear Speech parallel load, `~18–20 s` Clear Cleanup `decode`
    /// with `prefill` compiling silently in the background, `~32–35 s` combined).
    static func keyboardOptimizationSeconds(
        needsCohere: Bool,
        needsLocalCleanup: Bool
    ) -> Int {
        if needsCohere && needsLocalCleanup {
            return 35
        }
        if needsLocalCleanup {
            return 20
        }
        return 15
    }

    static func keyboardOptimizationDurationText(
        needsCohere: Bool,
        needsLocalCleanup: Bool
    ) -> String {
        "About \(keyboardOptimizationSeconds(needsCohere: needsCohere, needsLocalCleanup: needsLocalCleanup)) seconds"
    }

    private(set) var isLocalCleanupQueuedAfterCohere = false

    private let cohere: any CohereDownloadControlling
    private let localCleanup: any LocalCleanupDownloadControlling
    private let settingsStore: DictationSettingsStore
    private let backgroundService: BackgroundModelDownloadService?
    @ObservationIgnored private var heartbeatTask: Task<Void, Never>?

    init(
        cohere: any CohereDownloadControlling = CohereNanoDownloadManager.shared,
        localCleanup: any LocalCleanupDownloadControlling = LocalCleanupDownloadManager.shared,
        settingsStore: DictationSettingsStore = .shared,
        backgroundService: BackgroundModelDownloadService? = nil
    ) {
        self.cohere = cohere
        self.localCleanup = localCleanup
        self.settingsStore = settingsStore
        let usesSharedManagers = (cohere as AnyObject) === CohereNanoDownloadManager.shared
            && (localCleanup as AnyObject) === LocalCleanupDownloadManager.shared
        let resolvedBackgroundService = backgroundService ?? (usesSharedManagers ? .shared : nil)
        self.backgroundService = resolvedBackgroundService
        if let resolvedBackgroundService {
            self.isLocalCleanupQueuedAfterCohere = resolvedBackgroundService.isLocalCleanupQueuedAfterCohere
        }
        wireCallbacks()
    }

    private func setLocalCleanupQueued(_ queued: Bool) {
        isLocalCleanupQueuedAfterCohere = queued
        backgroundService?.isLocalCleanupQueuedAfterCohere = queued
    }

    private func startQueuedLocalCleanupIfEligible() {
        guard isLocalCleanupQueuedAfterCohere else { return }
        setLocalCleanupQueued(false)
        if !localCleanup.isInstalled
            && !localCleanup.isBusy
            && localCleanup.isKeyboardHardwareEligible
            && localCleanup.isDownloadConfigured {
            localCleanup.startDownload()
        }
        syncDownloadHeartbeat()
    }

    private func wireCallbacks() {
        cohere.onReadyForNextDownload = { [weak self] in
            self?.startQueuedLocalCleanupIfEligible()
        }
        cohere.onDownloadCompleted = { [weak self] succeeded in
            guard let self else { return }
            let wasQueued = self.isLocalCleanupQueuedAfterCohere
            self.setLocalCleanupQueued(false)
            let hasCompletedLocalArchive = self.backgroundService?.hasCompletedArchiveReadyToInstall(for: .localCleanup) ?? false
            if (wasQueued || hasCompletedLocalArchive) && succeeded
                && !self.localCleanup.isInstalled
                && !self.localCleanup.isBusy
                && self.localCleanup.isKeyboardHardwareEligible
                && self.localCleanup.isDownloadConfigured {
                self.localCleanup.startDownload()
            }
            self.syncDownloadHeartbeat()
        }
        cohere.onDownloadPausedForBackground = { [weak self] in
            self?.syncDownloadHeartbeat()
        }
        localCleanup.onDownloadCompleted = { [weak self] _ in
            self?.syncDownloadHeartbeat()
        }
        localCleanup.onDownloadPausedForBackground = { [weak self] in
            self?.syncDownloadHeartbeat()
        }
        backgroundService?.setReconnectionHandler { [weak self] snapshots in
            Task { @MainActor [weak self] in
                guard let self else { return }
                for snapshot in snapshots {
                    switch snapshot.kind {
                    case .cohereNano:
                        if !self.cohere.isInstalled && !self.cohere.isBusy {
                            self.cohere.startDownload()
                        }
                    case .localCleanup:
                        if !self.localCleanup.isInstalled && !self.localCleanup.isBusy {
                            self.localCleanup.startDownload()
                        }
                    }
                }
                self.syncDownloadHeartbeat()
            }
        }
        backgroundService?.setBackgroundArchiveCompletedHandler { [weak self] kind in
            Task { @MainActor [weak self] in
                guard let self else { return }
                switch kind {
                case .cohereNano:
                    self.cohere.resumeIfPausedForBackground()
                case .localCleanup:
                    if !self.cohere.isBusy {
                        self.localCleanup.resumeIfPausedForBackground()
                    } else {
                        self.setLocalCleanupQueued(true)
                    }
                }
                self.syncDownloadHeartbeat()
            }
        }
    }

    var isDownloadingAny: Bool {
        cohere.isBusy || localCleanup.isBusy || isLocalCleanupQueuedAfterCohere
    }

    var hasBackgroundPausedDownload: Bool {
        cohere.isPausedForBackground || localCleanup.isPausedForBackground
    }

    func cohereStatus() -> ModelRowStatus {
        switch cohere.state {
        case .ready:
            return .installed
        case .downloading(let received, let total):
            return .downloading(received: received, total: total)
        case .preparing:
            return .preparing
        case .failed(let message):
            return .failed(message)
        case .notInstalled:
            return .notInstalled(bytes: CohereNanoModelStore.release.bytes)
        }
    }

    func localCleanupStatus() -> ModelRowStatus {
        switch localCleanup.state {
        case .ready:
            return .installed
        case .downloading(let received, let total):
            return .downloading(received: received, total: total)
        case .preparing:
            return .preparing
        case .failed(let message):
            return .failed(message)
        case .notInstalled:
            if isLocalCleanupQueuedAfterCohere && (cohere.isBusy || cohere.isPausedForBackground) {
                return .queued
            }
            return .notInstalled(bytes: LocalCleanupModelStore.release.bytes)
        }
    }

    /// Computes one unified byte-weighted progress bar across the required local models so dual
    /// downloads advance smoothly from 0% to 100% without resetting mid-way.
    func combinedProgress(includesCohere: Bool, includesLocalCleanup: Bool) -> CombinedProgress {
        let cohereTotal: Int64 = includesCohere ? CohereNanoModelStore.release.bytes : 0
        let localTotal: Int64 = includesLocalCleanup ? LocalCleanupModelStore.release.bytes : 0
        let total = max(Int64(1), cohereTotal + localTotal)

        let cohereReceived: Int64 = {
            guard includesCohere else { return 0 }
            switch cohere.state {
            case .ready, .preparing:
                return cohereTotal
            case .downloading(let received, _):
                return min(max(0, received), cohereTotal)
            case .notInstalled, .failed:
                return min(max(0, cohere.partialDownloadBytes), cohereTotal)
            }
        }()

        let localReceived: Int64 = {
            guard includesLocalCleanup else { return 0 }
            switch localCleanup.state {
            case .ready, .preparing:
                return localTotal
            case .downloading(let received, _):
                return min(max(0, received), localTotal)
            case .notInstalled, .failed:
                return min(max(0, localCleanup.partialDownloadBytes), localTotal)
            }
        }()

        let received = min(total, cohereReceived + localReceived)
        let fraction = min(1.0, max(0.0, Double(received) / Double(total)))
        let both = includesCohere && includesLocalCleanup
        let paused = (includesCohere && cohere.isPausedForBackground)
            || (includesLocalCleanup && localCleanup.isPausedForBackground)

        let phaseTitle: String
        let statusLabel: String?
        if paused {
            phaseTitle = "Resuming download…"
            statusLabel = nil
        } else if includesCohere && !cohere.isInstalled {
            let prefix = both ? "1 of 2 · " : ""
            phaseTitle = "\(prefix)Clear Speech"
            switch cohere.state {
            case .preparing:
                statusLabel = "Preparing…"
            default:
                statusLabel = nil
            }
        } else if includesLocalCleanup && !localCleanup.isInstalled {
            let prefix = both ? "2 of 2 · " : ""
            phaseTitle = "\(prefix)Clear Cleanup"
            switch localCleanup.state {
            case .preparing:
                statusLabel = "Preparing…"
            default:
                statusLabel = nil
            }
        } else {
            phaseTitle = "Downloaded"
            statusLabel = nil
        }

        return CombinedProgress(
            receivedBytes: received,
            totalBytes: cohereTotal + localTotal,
            fraction: fraction,
            phaseTitle: phaseTitle,
            statusLabel: statusLabel,
            isPausedForBackground: paused
        )
    }

    func pendingBytes(needsCohere: Bool, needsLocalCleanup: Bool) -> Int64 {
        var total: Int64 = 0
        if needsCohere && !cohere.isInstalled {
            total += CohereNanoModelStore.release.bytes
        }
        if needsLocalCleanup && !localCleanup.isInstalled {
            total += LocalCleanupModelStore.release.bytes
        }
        return total
    }

    func formattedPendingSize(needsCohere: Bool, needsLocalCleanup: Bool) -> String {
        let bytes = pendingBytes(needsCohere: needsCohere, needsLocalCleanup: needsLocalCleanup)
        return ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    func startDownloads(needsCohere: Bool, needsLocalCleanup: Bool) {
        let wantCohere = needsCohere && !cohere.isInstalled && cohere.isKeyboardHardwareEligible
        let wantLocal = needsLocalCleanup
            && !localCleanup.isInstalled
            && localCleanup.isKeyboardHardwareEligible
            && localCleanup.isDownloadConfigured

        if wantCohere {
            setLocalCleanupQueued(wantLocal && !localCleanup.isBusy)
            if !cohere.isBusy {
                cohere.startDownload()
            }
        } else if wantLocal {
            setLocalCleanupQueued(false)
            if !localCleanup.isBusy {
                localCleanup.startDownload()
            }
        }
        syncDownloadHeartbeat()
    }

    func resumeBackgroundInterruptedDownloadsIfNeeded() {
        let cohereArchiveReady = !cohere.isInstalled && !cohere.isBusy
            && (backgroundService?.hasCompletedArchiveReadyToInstall(for: .cohereNano) ?? false)
        let localArchiveReady = !localCleanup.isInstalled && !localCleanup.isBusy
            && (backgroundService?.hasCompletedArchiveReadyToInstall(for: .localCleanup) ?? false)

        if cohere.isPausedForBackground || cohereArchiveReady {
            if localArchiveReady {
                setLocalCleanupQueued(true)
            }
            cohere.resumeIfPausedForBackground()
        } else if localCleanup.isPausedForBackground || localArchiveReady {
            localCleanup.resumeIfPausedForBackground()
        }
        syncDownloadHeartbeat()
    }

    func cancelAllDownloads() {
        setLocalCleanupQueued(false)
        if cohere.isBusy || cohere.isPausedForBackground {
            cohere.cancelDownload()
        }
        if localCleanup.isBusy || localCleanup.isPausedForBackground {
            localCleanup.cancelDownload()
        }
        backgroundService?.cancel(kind: .cohereNano, discardPartial: true)
        backgroundService?.cancel(kind: .localCleanup, discardPartial: true)
        syncDownloadHeartbeat()
    }

    private func syncDownloadHeartbeat() {
        if isDownloadingAny {
            settingsStore.recordActiveModelDownloadHeartbeat()
            guard heartbeatTask == nil else { return }
            heartbeatTask = Task { @MainActor [weak self] in
                while let self, !Task.isCancelled, self.isDownloadingAny {
                    self.settingsStore.recordActiveModelDownloadHeartbeat()
                    try? await Task.sleep(for: .seconds(5))
                }
                if let self, !self.isDownloadingAny {
                    self.settingsStore.clearActiveModelDownloadHeartbeat()
                    self.heartbeatTask = nil
                }
            }
        } else {
            heartbeatTask?.cancel()
            heartbeatTask = nil
            settingsStore.clearActiveModelDownloadHeartbeat()
        }
    }
}

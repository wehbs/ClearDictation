import ClearDictationKit
import Foundation
import Observation

@MainActor
protocol CohereDownloadControlling: AnyObject {
    var state: CohereNanoDownloadManager.State { get }
    var isInstalled: Bool { get }
    var isBusy: Bool { get }
    var isKeyboardHardwareEligible: Bool { get }
    var onReadyForNextDownload: (() -> Void)? { get set }
    var onDownloadCompleted: ((Bool) -> Void)? { get set }
    func startDownload()
    func cancelDownload()
}

@MainActor
protocol LocalCleanupDownloadControlling: AnyObject {
    var state: LocalCleanupDownloadManager.State { get }
    var isInstalled: Bool { get }
    var isBusy: Bool { get }
    var isKeyboardHardwareEligible: Bool { get }
    var isDownloadConfigured: Bool { get }
    func startDownload()
    func cancelDownload()
}

extension CohereNanoDownloadManager: CohereDownloadControlling {}
extension LocalCleanupDownloadManager: LocalCleanupDownloadControlling {}

/// Coordinates on-device downloads (`Cohere Nano` first, overlapping `Clear Local`'s network fetch
/// once Cohere's archive verifies) across Onboarding, Home, and Settings so one tap installs both
/// cleanly while preserving Cohere Nano if Clear Local fails.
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

    static let shared = ModelSetupCoordinator()

    /// Realistic one-time keyboard Neural Engine setup duration copy matching physical iPhone
    /// timings (`~12–15 s` Cohere Nano v2 parallel load, `~18–20 s` Clear Local v4.2 `decode`
    /// with `prefill` compiling silently in the background, `~32–35 s` combined).
    static func keyboardOptimizationDurationText(
        needsCohere: Bool,
        needsLocalCleanup: Bool
    ) -> String {
        if needsCohere && needsLocalCleanup {
            return "About 35 seconds"
        }
        if needsLocalCleanup {
            return "About 20 seconds"
        }
        return "About 15 seconds"
    }

    private(set) var isLocalCleanupQueuedAfterCohere = false

    private let cohere: any CohereDownloadControlling
    private let localCleanup: any LocalCleanupDownloadControlling

    init(
        cohere: any CohereDownloadControlling = CohereNanoDownloadManager.shared,
        localCleanup: any LocalCleanupDownloadControlling = LocalCleanupDownloadManager.shared
    ) {
        self.cohere = cohere
        self.localCleanup = localCleanup
        wireCallbacks()
    }

    private func startQueuedLocalCleanupIfEligible() {
        guard isLocalCleanupQueuedAfterCohere else { return }
        isLocalCleanupQueuedAfterCohere = false
        if !localCleanup.isInstalled
            && !localCleanup.isBusy
            && localCleanup.isKeyboardHardwareEligible
            && localCleanup.isDownloadConfigured {
            localCleanup.startDownload()
        }
    }

    private func wireCallbacks() {
        cohere.onReadyForNextDownload = { [weak self] in
            self?.startQueuedLocalCleanupIfEligible()
        }
        cohere.onDownloadCompleted = { [weak self] succeeded in
            guard let self else { return }
            guard self.isLocalCleanupQueuedAfterCohere else { return }
            guard succeeded else {
                self.isLocalCleanupQueuedAfterCohere = false
                return
            }
            self.startQueuedLocalCleanupIfEligible()
        }
    }

    var isDownloadingAny: Bool {
        cohere.isBusy || localCleanup.isBusy || isLocalCleanupQueuedAfterCohere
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
            if isLocalCleanupQueuedAfterCohere && cohere.isBusy {
                return .queued
            }
            return .notInstalled(bytes: LocalCleanupModelStore.release.bytes)
        }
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
            isLocalCleanupQueuedAfterCohere = wantLocal && !localCleanup.isBusy
            if !cohere.isBusy {
                cohere.startDownload()
            }
        } else if wantLocal {
            isLocalCleanupQueuedAfterCohere = false
            if !localCleanup.isBusy {
                localCleanup.startDownload()
            }
        }
    }

    func cancelAllDownloads() {
        isLocalCleanupQueuedAfterCohere = false
        if cohere.isBusy {
            cohere.cancelDownload()
        }
        if localCleanup.isBusy {
            localCleanup.cancelDownload()
        }
    }
}

import ClearDictationKit
import Foundation
import Observation

@MainActor
protocol CohereDownloadControlling: AnyObject {
    var state: CohereNanoDownloadManager.State { get }
    var isInstalled: Bool { get }
    var isBusy: Bool { get }
    var isKeyboardHardwareEligible: Bool { get }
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

/// Coordinates sequential on-device downloads (`Cohere Nano` first, then `Clear Local`) across
/// Onboarding, Home, and Settings so one tap starts both downloads without overlapping peak RAM
/// or storage decompression, and preserves Cohere Nano if Clear Local fails.
@MainActor
@Observable
final class ModelSetupCoordinator {
    enum ModelRowStatus: Equatable {
        case installed
        case downloading(received: Int64, total: Int64)
        case preparing
        case warming
        case queued
        case notInstalled(bytes: Int64)
        case failed(String)

        var isComplete: Bool {
            self == .installed
        }

        var isActive: Bool {
            switch self {
            case .downloading, .preparing, .warming, .queued:
                true
            default:
                false
            }
        }
    }

    static let shared = ModelSetupCoordinator()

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

    private func wireCallbacks() {
        cohere.onDownloadCompleted = { [weak self] succeeded in
            guard let self else { return }
            guard self.isLocalCleanupQueuedAfterCohere else { return }
            self.isLocalCleanupQueuedAfterCohere = false
            guard succeeded else { return }
            if !self.localCleanup.isInstalled
                && !self.localCleanup.isBusy
                && self.localCleanup.isKeyboardHardwareEligible
                && self.localCleanup.isDownloadConfigured {
                self.localCleanup.startDownload()
            }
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
        case .warmingNeuralEngine:
            return .warming
        case .failed(let message):
            return .failed(message)
        case .notInstalled:
            return .notInstalled(bytes: CohereNanoModelStore.release.bytes)
        }
    }

    func localCleanupStatus() -> ModelRowStatus {
        switch localCleanup.state {
        case .ready(_, let aneWarmed):
            return aneWarmed ? .installed : .warming
        case .downloading(let received, let total):
            return .downloading(received: received, total: total)
        case .preparing:
            return .preparing
        case .warmingNeuralEngine:
            return .warming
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

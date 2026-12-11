import Foundation
import os
#if canImport(Network)
import Network
#endif

/// Tight, adaptive timeout policy for streaming Apple Private Cloud Compute cleanup so a low-service
/// or zombie cellular connection falls back rapidly to raw on-device transcription (or Apple On-Device).
struct CleanupStreamTimeoutPolicy: Equatable, Sendable {
    let firstToken: Duration
    let interChunkStall: Duration
    let totalCeiling: Duration

    /// Default tight policy tuned against real on-device 5G/Wi-Fi PCC benchmarks (~0.5–1.0 s TTFT):
    /// - First token: 3.0 s for typical clips (<= 250 chars), scaling up to 4.0 s max for long dictations.
    /// - Mid-stream stall: 2.0 s without new text once tokens start arriving.
    /// - Total ceiling: 6.0 s minimum, scaling up to 15.0 s max for very long multi-paragraph transcripts.
    static func privateCloud(transcriptLength: Int) -> CleanupStreamTimeoutPolicy {
        let extraFirstTokenSeconds = min(1.0, max(0.0, Double(transcriptLength - 250)) / 600.0)
        let firstTokenMs = Int(((3.0 + extraFirstTokenSeconds) * 1000.0).rounded())
        let totalSeconds = max(6.0, min(15.0, 5.0 + Double(transcriptLength) / 80.0))
        let totalMs = Int((totalSeconds * 1000.0).rounded())
        return CleanupStreamTimeoutPolicy(
            firstToken: .milliseconds(firstTokenMs),
            interChunkStall: .seconds(2),
            totalCeiling: .milliseconds(totalMs)
        )
    }

    /// Safety ceiling for Apple On-Device cleanup so even a wedged local model daemon never hangs dictation.
    static let onDeviceSafetyCeiling: Duration = .seconds(8)
}

enum CleanupTimeoutReason: Equatable, Sendable {
    case firstToken
    case midStreamStall
    case totalCeiling

    var description: String {
        switch self {
        case .firstToken:
            "Private Cloud timed out waiting for first token."
        case .midStreamStall:
            "Private Cloud stalled mid-response."
        case .totalCeiling:
            "Private Cloud exceeded total time limit."
        }
    }
}

/// Thread-safe handle passed into timed streaming operations so incoming tokens reset the stall timer
/// and late chunks can check `isFinished` before mutating UI state.
final class StreamProgressToken: Sendable {
    private let onProgress: @Sendable () -> Void
    private let checkFinished: @Sendable () -> Bool

    init(
        onProgress: @escaping @Sendable () -> Void,
        checkFinished: @escaping @Sendable () -> Bool
    ) {
        self.onProgress = onProgress
        self.checkFinished = checkFinished
    }

    var isFinished: Bool {
        checkFinished()
    }

    func noteProgress() {
        onProgress()
    }
}

/// Non-blocking race between an async streaming operation and first-token / mid-stream-stall / total timers.
///
/// Unlike `withThrowingTaskGroup` (which waits for all child tasks to exit even after cancellation),
/// this resumes the caller the exact millisecond a timeout fires—crucial when a hung FoundationModels
/// XPC call on zombie cellular does not immediately honor `Task.cancel()`.
enum CleanupTimeoutRace {
    private final class RaceBox<Value: Sendable>: Sendable {
        private struct Storage {
            var continuation: CheckedContinuation<Value, Error>?
            var pendingResult: Result<Value, Error>?
            var finished = false
            var progressGeneration: UInt64 = 0
            var workTask: Task<Void, Never>?
            var progressTimer: Task<Void, Never>?
            var totalTimer: Task<Void, Never>?
        }

        private let state = OSAllocatedUnfairLock(initialState: Storage())

        var isFinished: Bool {
            state.withLock { $0.finished }
        }

        func installContinuation(_ continuation: CheckedContinuation<Value, Error>) {
            let immediate: Result<Value, Error>? = state.withLock { storage in
                if let pending = storage.pendingResult {
                    storage.pendingResult = nil
                    return pending
                }
                storage.continuation = continuation
                return nil
            }
            if let immediate {
                continuation.resume(with: immediate)
            }
        }

        @discardableResult
        func resolve(_ result: Result<Value, Error>) -> Bool {
            let cleanup: (
                continuation: CheckedContinuation<Value, Error>?,
                work: Task<Void, Never>?,
                progress: Task<Void, Never>?,
                total: Task<Void, Never>?
            )? = state.withLock { storage in
                guard !storage.finished else { return nil }
                storage.finished = true
                let cont = storage.continuation
                storage.continuation = nil
                if cont == nil {
                    storage.pendingResult = result
                }
                let work = storage.workTask
                let progress = storage.progressTimer
                let total = storage.totalTimer
                storage.workTask = nil
                storage.progressTimer = nil
                storage.totalTimer = nil
                return (cont, work, progress, total)
            }
            guard let cleanup else { return false }
            cleanup.progress?.cancel()
            cleanup.total?.cancel()
            cleanup.work?.cancel()
            cleanup.continuation?.resume(with: result)
            return true
        }

        @discardableResult
        func resolveTimeout(
            expectedProgressGeneration: UInt64?,
            makeError: () -> Error
        ) -> Bool {
            let cleanup: (
                continuation: CheckedContinuation<Value, Error>?,
                work: Task<Void, Never>?,
                progress: Task<Void, Never>?,
                total: Task<Void, Never>?
            )? = state.withLock { storage in
                guard !storage.finished else { return nil }
                if let expectedProgressGeneration,
                   storage.progressGeneration != expectedProgressGeneration {
                    return nil
                }
                storage.finished = true
                let cont = storage.continuation
                storage.continuation = nil
                let work = storage.workTask
                let progress = storage.progressTimer
                let total = storage.totalTimer
                storage.workTask = nil
                storage.progressTimer = nil
                storage.totalTimer = nil
                return (cont, work, progress, total)
            }
            guard let cleanup else { return false }
            cleanup.progress?.cancel()
            cleanup.total?.cancel()
            cleanup.work?.cancel()
            let error = makeError()
            if let continuation = cleanup.continuation {
                continuation.resume(with: .failure(error))
            } else {
                let lateContinuation: CheckedContinuation<Value, Error>? = state.withLock { storage in
                    if let cont = storage.continuation {
                        storage.continuation = nil
                        return cont
                    }
                    storage.pendingResult = .failure(error)
                    return nil
                }
                lateContinuation?.resume(with: .failure(error))
            }
            return true
        }

        func armProgressTimer(
            duration: Duration,
            makeError: @escaping @Sendable () -> Error
        ) {
            let previous: Task<Void, Never>? = state.withLock { storage in
                guard !storage.finished else { return nil }
                storage.progressGeneration &+= 1
                let expectedGen = storage.progressGeneration
                let prev = storage.progressTimer
                let next = Task.detached(priority: .userInitiated) { [weak self] in
                    do {
                        try await Task.sleep(for: duration)
                    } catch {
                        return
                    }
                    guard !Task.isCancelled, let self else { return }
                    _ = self.resolveTimeout(
                        expectedProgressGeneration: expectedGen,
                        makeError: makeError
                    )
                }
                storage.progressTimer = next
                return prev
            }
            previous?.cancel()
        }

        func armTotalTimer(
            duration: Duration,
            makeError: @escaping @Sendable () -> Error
        ) {
            let previous: Task<Void, Never>? = state.withLock { storage in
                guard !storage.finished else { return nil }
                let prev = storage.totalTimer
                let next = Task.detached(priority: .userInitiated) { [weak self] in
                    do {
                        try await Task.sleep(for: duration)
                    } catch {
                        return
                    }
                    guard !Task.isCancelled, let self else { return }
                    _ = self.resolveTimeout(
                        expectedProgressGeneration: nil,
                        makeError: makeError
                    )
                }
                storage.totalTimer = next
                return prev
            }
            previous?.cancel()
        }

        func setWorkTask(_ task: Task<Void, Never>) {
            let shouldCancel = state.withLock { storage -> Bool in
                if storage.finished {
                    return true
                }
                storage.workTask = task
                return false
            }
            if shouldCancel {
                task.cancel()
            }
        }
    }

    static func run<Value: Sendable>(
        policy: CleanupStreamTimeoutPolicy,
        timeoutError: @escaping @Sendable (CleanupTimeoutReason) -> Error,
        operation: @escaping @Sendable (StreamProgressToken) async throws -> Value
    ) async throws -> Value {
        try Task.checkCancellation()

        let race = RaceBox<Value>()
        let token = StreamProgressToken(
            onProgress: { [weak race] in
                race?.armProgressTimer(duration: policy.interChunkStall) {
                    timeoutError(.midStreamStall)
                }
            },
            checkFinished: { [weak race] in
                race?.isFinished ?? true
            }
        )

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                race.installContinuation(continuation)
                guard !race.isFinished else { return }

                race.armProgressTimer(duration: policy.firstToken) {
                    timeoutError(.firstToken)
                }
                race.armTotalTimer(duration: policy.totalCeiling) {
                    timeoutError(.totalCeiling)
                }

                let work = Task.detached(priority: .userInitiated) {
                    do {
                        let value = try await operation(token)
                        _ = race.resolve(.success(value))
                    } catch {
                        _ = race.resolve(.failure(error))
                    }
                }
                race.setWorkTask(work)
            }
        } onCancel: {
            _ = race.resolve(.failure(CancellationError()))
        }
    }

    static func run<Value: Sendable>(
        timeout: Duration,
        timeoutError: @escaping @Sendable () -> Error,
        operation: @escaping @Sendable () async throws -> Value
    ) async throws -> Value {
        try Task.checkCancellation()

        let race = RaceBox<Value>()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                race.installContinuation(continuation)
                guard !race.isFinished else { return }

                race.armTotalTimer(duration: timeout, makeError: timeoutError)

                let work = Task.detached(priority: .userInitiated) {
                    do {
                        let value = try await operation()
                        _ = race.resolve(.success(value))
                    } catch {
                        _ = race.resolve(.failure(error))
                    }
                }
                race.setWorkTask(work)
            }
        } onCancel: {
            _ = race.resolve(.failure(CancellationError()))
        }
    }
}

/// Passive `NWPathMonitor` wrapper so Airplane Mode / No Service skips Private Cloud in 0 ms.
/// Assumes online until the first path callback arrives so cold launches never falsely skip PCC.
final class CleanupNetworkMonitor: Sendable {
    static let shared = CleanupNetworkMonitor()

    private struct State: Sendable {
        var started = false
        var hasObservedPath = false
        var isOffline = false
    }

    private let state = OSAllocatedUnfairLock(initialState: State())
    #if canImport(Network)
    private let queue = DispatchQueue(label: "wehbellc.ClearDictation.NetworkMonitor", qos: .utility)
    nonisolated(unsafe) private var monitor: NWPathMonitor?
    #endif

    func startIfNeeded() {
        #if canImport(Network)
        let shouldStart = state.withLock { storage -> Bool in
            guard !storage.started else { return false }
            storage.started = true
            return true
        }
        guard shouldStart else { return }

        let pathMonitor = NWPathMonitor()
        pathMonitor.pathUpdateHandler = { [weak self] path in
            self?.state.withLock { storage in
                storage.hasObservedPath = true
                // Only `.unsatisfied` means definitely offline; `.requiresConnection` (e.g., on-demand VPN
                // or dormant cellular interface) can still bring up connectivity when PCC connects.
                storage.isOffline = (path.status == .unsatisfied)
            }
        }
        monitor = pathMonitor
        pathMonitor.start(queue: queue)
        #endif
    }

    /// True only once `NWPathMonitor` has confirmed the device is unsatisfied/offline.
    var isDefinitelyOffline: Bool {
        startIfNeeded()
        return state.withLock { $0.hasObservedPath && $0.isOffline }
    }
}

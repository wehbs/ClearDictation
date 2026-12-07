// Adapted from Hex (https://github.com/anomalyco/hex)
// Copyright (c) 2026 Christopher Langton — MIT License.
// See THIRD_PARTY_NOTICES.md for full license terms.

import CoreML
import Foundation

/// Downloads, verifies (exact byte size + streaming SHA-256), unpacks, and compiles
/// Cohere Transcribe 2.0 Nano Core ML bundles in the companion app only.
/// The keyboard extension never performs network downloads or `.mlpackage` compilation.
public enum CohereNanoInstaller {
    public enum InstallError: Error, Equatable, LocalizedError {
        case badStatus(Int)
        case sizeMismatch(got: Int64, expected: Int64)
        case checksumMismatch
        case invalidBundle
        case insufficientDiskSpace(needed: Int64, available: Int64)
        case compileFailed(String)

        public var errorDescription: String? {
            switch self {
            case .badStatus(let status):
                "Model download failed with HTTP \(status)."
            case .sizeMismatch(let got, let expected):
                "Downloaded \(got) bytes for Cohere Nano, expected \(expected)."
            case .checksumMismatch:
                "Downloaded Cohere Nano archive failed SHA-256 verification."
            case .invalidBundle:
                "The downloaded Cohere Nano archive is missing required files."
            case .insufficientDiskSpace(let needed, _):
                "Free up at least \(ByteCountFormatter.string(fromByteCount: needed, countStyle: .file)) to install Cohere Nano."
            case .compileFailed(let message):
                "Could not compile Core ML model: \(message)"
            }
        }
    }

    public static let archiveLimits = CohereNanoArchive.Limits(entries: 64, bytes: 600 << 20)
    /// Transient peak during unpack + Core ML compile is ~1.33 GB; settled on disk is ~440 MB.
    public static let freeSpaceNeeded: Int64 = 1_500_000_000

    public static func partialURL(
        for release: CohereNanoModelStore.Release = CohereNanoModelStore.release,
        in root: URL = CohereNanoModelStore.modelsRoot
    ) -> URL {
        root.appendingPathComponent("\(release.asset).partial", isDirectory: false)
    }

    private static func stagingURL(in root: URL) -> URL {
        root.appendingPathComponent(".\(CohereNanoModelStore.folderName).unpacking", isDirectory: true)
    }

    @discardableResult
    public static func install(
        release: CohereNanoModelStore.Release = CohereNanoModelStore.release,
        root: URL = CohereNanoModelStore.modelsRoot,
        fetch: (URL) async throws -> Void,
        compile: (URL) async throws -> URL = { try await MLModel.compileModel(at: $0) },
        preparing: () -> Void = {}
    ) async throws -> URL {
        let fm = FileManager.default
        try CohereNanoModelStore.prepareRoot(root)
        let target = root.appendingPathComponent(CohereNanoModelStore.folderName, isDirectory: true)
        if CohereNanoModelStore.installed(in: target, release: release, requiresMarker: true) != nil {
            return target
        }

        if let free = CohereNanoModelStore.freeDiskSpaceBytes(at: root), free < freeSpaceNeeded {
            throw InstallError.insufficientDiskSpace(needed: freeSpaceNeeded, available: free)
        }

        let partial = partialURL(for: release, in: root)
        if let size = CohereNanoModelStore.fileSize(of: partial), size > release.bytes {
            try? fm.removeItem(at: partial)
        }
        try await fetch(partial)
        try Task.checkCancellation()
        do {
            try verify(partial, release: release)
        } catch {
            try? fm.removeItem(at: partial)
            throw error
        }
        preparing()

        let staging = stagingURL(in: root)
        try? fm.removeItem(at: staging)
        try fm.createDirectory(at: staging, withIntermediateDirectories: true)
        do {
            try CohereNanoArchive.unpack(
                archive: partial,
                destination: staging,
                roots: CohereNanoModelStore.archiveEntries,
                limits: archiveLimits
            )
            let encPkg = staging.appendingPathComponent(CohereNanoModelStore.encoderPackageName, isDirectory: true)
            let decPkg = staging.appendingPathComponent(CohereNanoModelStore.decoderPackageName, isDirectory: true)
            guard isDirectory(encPkg, fm), isDirectory(decPkg, fm),
                  CohereNanoModelStore.requiredFiles.allSatisfy({
                      fm.fileExists(atPath: staging.appendingPathComponent($0).path)
                  }) else {
                throw InstallError.invalidBundle
            }
            try Task.checkCancellation()

            // Compile each package and delete its raw .mlpackage immediately to limit peak disk use.
            try await compileAndReplace(
                package: encPkg,
                destination: staging.appendingPathComponent(release.compiledEncoderName, isDirectory: true),
                compile: compile,
                fm: fm
            )
            try Task.checkCancellation()
            try await compileAndReplace(
                package: decPkg,
                destination: staging.appendingPathComponent(release.compiledDecoderName, isDirectory: true),
                compile: compile,
                fm: fm
            )
            try Task.checkCancellation()

            if fm.fileExists(atPath: target.path) {
                try? fm.removeItem(at: target.appendingPathComponent(CohereNanoModelStore.completeMarker))
                try fm.removeItem(at: target)
            }
            try fm.moveItem(at: staging, to: target)
            try Data(release.sha256.utf8).write(
                to: target.appendingPathComponent(CohereNanoModelStore.completeMarker),
                options: .atomic
            )
            try? fm.removeItem(at: partial)
            CohereNanoLoadGuard().reset()
            return target
        } catch {
            try? fm.removeItem(at: staging)
            if !(error is CancellationError) {
                try? fm.removeItem(at: partial)
            }
            throw error
        }
    }

    private static func compileAndReplace(
        package: URL,
        destination: URL,
        compile: (URL) async throws -> URL,
        fm: FileManager
    ) async throws {
        let compiled: URL
        do {
            compiled = try await compile(package)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw InstallError.compileFailed(error.localizedDescription)
        }
        do {
            try fm.moveItem(at: compiled, to: destination)
        } catch {
            try? fm.removeItem(at: compiled)
            throw error
        }
        try fm.removeItem(at: package)
    }

    public static func verify(_ archive: URL, release: CohereNanoModelStore.Release) throws {
        let got = CohereNanoModelStore.fileSize(of: archive) ?? 0
        guard got == release.bytes else {
            throw InstallError.sizeMismatch(got: got, expected: release.bytes)
        }
        guard try CohereNanoModelStore.sha256(of: archive) == release.sha256 else {
            throw InstallError.checksumMismatch
        }
    }

    public static func removePartial(
        release: CohereNanoModelStore.Release = CohereNanoModelStore.release,
        root: URL = CohereNanoModelStore.modelsRoot
    ) {
        let fm = FileManager.default
        try? fm.removeItem(at: partialURL(for: release, in: root))
        try? fm.removeItem(at: stagingURL(in: root))
    }

    @discardableResult
    public static func remove(
        release: CohereNanoModelStore.Release = CohereNanoModelStore.release,
        root: URL = CohereNanoModelStore.modelsRoot
    ) -> Int64 {
        let fm = FileManager.default
        let target = root.appendingPathComponent(CohereNanoModelStore.folderName, isDirectory: true)
        let partial = partialURL(for: release, in: root)
        let staging = stagingURL(in: root)
        let freed = CohereNanoModelStore.bytesOnDisk(at: target)
            + CohereNanoModelStore.bytesOnDisk(at: staging)
            + (CohereNanoModelStore.fileSize(of: partial) ?? 0)
        try? fm.removeItem(at: target.appendingPathComponent(CohereNanoModelStore.completeMarker))
        for url in [target, staging, partial] {
            try? fm.removeItem(at: url)
        }
        CohereNanoLoadGuard().reset()
        return freed
    }

    public static func fetchArchive(
        release: CohereNanoModelStore.Release = CohereNanoModelStore.release,
        to partial: URL,
        session: URLSession = .shared,
        progress: @escaping @Sendable (Int64, Int64) -> Void = { _, _ in }
    ) async throws {
        let offset = CohereNanoModelStore.fileSize(of: partial) ?? 0
        guard offset < release.bytes else {
            progress(release.bytes, release.bytes)
            return
        }
        var request = URLRequest(url: release.downloadURL)
        if offset > 0 {
            request.setValue("bytes=\(offset)-", forHTTPHeaderField: "Range")
        }
        let writer = CohereNanoArchiveWriter(url: partial, offset: offset, expected: release.bytes, progress: progress)
        try await writer.run(request, session: session)
    }

    private static func isDirectory(_ url: URL, _ fm: FileManager) -> Bool {
        var isDir: ObjCBool = false
        return fm.fileExists(atPath: url.path, isDirectory: &isDir) && isDir.boolValue
    }
}

private final class CohereNanoArchiveWriter: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private let url: URL
    private let offset: Int64
    private let expected: Int64
    private let progress: @Sendable (Int64, Int64) -> Void
    private var handle: FileHandle?
    private var written: Int64 = 0
    private var lastReported: Int64 = -1
    private var failure: Error?
    private var continuation: CheckedContinuation<Void, Error>?

    init(url: URL, offset: Int64, expected: Int64, progress: @escaping @Sendable (Int64, Int64) -> Void) {
        self.url = url
        self.offset = offset
        self.expected = expected
        self.progress = progress
        if !FileManager.default.fileExists(atPath: url.path) {
            FileManager.default.createFile(atPath: url.path, contents: nil)
        }
    }

    func run(_ request: URLRequest, session: URLSession) async throws {
        let task = session.dataTask(with: request)
        task.delegate = self
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                lock.withLock { self.continuation = continuation }
                task.resume()
            }
        } onCancel: {
            task.cancel()
        }
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void
    ) {
        let status = (response as? HTTPURLResponse)?.statusCode ?? (response.url?.isFileURL == true ? 200 : 0)
        let opened: (Bool, Int64) = lock.withLock {
            guard status == 200 || status == 206, let handle = try? FileHandle(forWritingTo: url) else {
                failure = CohereNanoInstaller.InstallError.badStatus(status)
                return (false, 0)
            }
            let start = status == 206 ? offset : 0
            try? handle.truncate(atOffset: UInt64(start))
            _ = try? handle.seekToEnd()
            written = start
            lastReported = start
            self.handle = handle
            return (true, start)
        }
        if opened.0 && opened.1 > 0 {
            progress(opened.1, expected)
        }
        completionHandler(opened.0 ? .allow : .cancel)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        let report: Int64? = lock.withLock {
            guard let handle else { return nil }
            let next = written + Int64(data.count)
            guard next <= expected else {
                failure = CohereNanoInstaller.InstallError.sizeMismatch(got: next, expected: expected)
                dataTask.cancel()
                return nil
            }
            do {
                try handle.write(contentsOf: data)
            } catch {
                failure = error
                dataTask.cancel()
                return nil
            }
            written = next
            let step = max(Int64(1), expected / 200)
            guard written - lastReported >= step || written == expected else { return nil }
            lastReported = written
            return written
        }
        if let report {
            progress(report, expected)
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let (continuation, result): (CheckedContinuation<Void, Error>?, Error?) = lock.withLock {
            try? handle?.close()
            handle = nil
            let continuation = self.continuation
            self.continuation = nil
            return (continuation, failure ?? error)
        }
        if let result {
            continuation?.resume(throwing: result)
        } else {
            continuation?.resume()
        }
    }
}

import CoreML
import Foundation

/// Downloads, verifies (exact byte size + streaming SHA-256), unpacks, compiles Core ML weights,
/// and pre-compiles `tokenizer.bin` for Clear Dictation's local cleanup LLM (`LFM3-1.7B mixed_8_4`)
/// in the companion app only.
///
/// The keyboard extension never performs network downloads, `.mlpackage` compilation, or JSON
/// tokenizer parsing.
public enum LocalCleanupInstaller {
    public enum InstallError: Error, Equatable, LocalizedError {
        case releaseNotConfigured
        case badStatus(Int)
        case sizeMismatch(got: Int64, expected: Int64)
        case checksumMismatch
        case invalidBundle
        case insufficientDiskSpace(needed: Int64, available: Int64)
        case compileFailed(String)

        public var errorDescription: String? {
            switch self {
            case .releaseNotConfigured:
                "Clear Local model download isn't published for this build yet."
            case .badStatus(let status):
                "Clear Local download failed with HTTP \(status)."
            case .sizeMismatch(let got, let expected):
                "Downloaded \(got) bytes for Clear Local, expected \(expected)."
            case .checksumMismatch:
                "Downloaded Clear Local archive failed SHA-256 verification."
            case .invalidBundle:
                "The Clear Local model archive is missing required files."
            case .insufficientDiskSpace(let needed, _):
                "Free up at least \(ByteCountFormatter.string(fromByteCount: needed, countStyle: .file)) to install Clear Local."
            case .compileFailed(let message):
                "Could not compile Clear Local model: \(message)"
            }
        }
    }

    /// Uncompressed archive ceiling (`2.2 GB` across up to 64 entries — safely inside non-ZIP64 4 GB limit).
    public static let archiveLimits = CohereNanoArchive.Limits(entries: 64, bytes: 2_200 << 20)
    /// Transient peak during zip + unpack + Core ML compile (~3.2 GB); settled on disk is ~1.35 GB.
    public static let freeSpaceNeeded: Int64 = 3_200_000_000

    public static func partialURL(
        for release: LocalCleanupModelStore.Release = LocalCleanupModelStore.release,
        in root: URL = LocalCleanupModelStore.modelsRoot
    ) -> URL {
        root.appendingPathComponent("\(release.asset).partial", isDirectory: false)
    }

    private static func stagingURL(in root: URL) -> URL {
        root.appendingPathComponent(".\(LocalCleanupModelStore.folderName).unpacking", isDirectory: true)
    }

    @discardableResult
    public static func install(
        release: LocalCleanupModelStore.Release = LocalCleanupModelStore.release,
        root: URL = LocalCleanupModelStore.modelsRoot,
        fetch: (URL) async throws -> Void,
        compile: (URL) async throws -> URL = { try await MLModel.compileModel(at: $0) },
        preparing: () -> Void = {}
    ) async throws -> URL {
        guard release.isDownloadConfigured else {
            throw InstallError.releaseNotConfigured
        }
        let fm = FileManager.default
        try LocalCleanupModelStore.prepareRoot(root)
        let target = root.appendingPathComponent(LocalCleanupModelStore.folderName, isDirectory: true)
        let activePartialName = "\(release.asset).partial"
        if LocalCleanupModelStore.installed(in: target, release: release, requiresMarker: true) != nil {
            removePartial(release: release, root: root)
            removeLegacyVersions(in: root, keepingPartialNamed: activePartialName)
            return target
        }

        // Reclaim older installed versions (e.g. `clear-local-v1`, ~1.35 GB) before checking
        // free space so upgrading on-device doesn't require double disk headroom.
        removeLegacyVersions(in: root, keepingPartialNamed: activePartialName)

        let partial = partialURL(for: release, in: root)
        if let size = CohereNanoModelStore.fileSize(of: partial), size > release.bytes {
            try? fm.removeItem(at: partial)
        }
        let existingPartial = CohereNanoModelStore.fileSize(of: partial) ?? 0
        if let free = CohereNanoModelStore.freeDiskSpaceBytes(at: root),
           free + existingPartial < freeSpaceNeeded {
            throw InstallError.insufficientDiskSpace(needed: freeSpaceNeeded, available: free)
        }

        do {
            try await fetch(partial)
        } catch let installError as InstallError {
            switch installError {
            case .badStatus(416), .sizeMismatch:
                try? fm.removeItem(at: partial)
            default:
                break
            }
            throw installError
        }
        try Task.checkCancellation()
        preparing()
        do {
            try verify(partial, release: release)
        } catch {
            try? fm.removeItem(at: partial)
            throw error
        }

        let staging = stagingURL(in: root)
        try? fm.removeItem(at: staging)
        try fm.createDirectory(at: staging, withIntermediateDirectories: true)
        do {
            try CohereNanoArchive.unpack(
                archive: partial,
                destination: staging,
                roots: LocalCleanupModelStore.archiveEntries,
                limits: archiveLimits
            )
            let modelPkg = staging.appendingPathComponent(LocalCleanupModelStore.modelPackageName, isDirectory: true)
            guard isDirectory(modelPkg, fm),
                  LocalCleanupModelStore.requiredFiles.allSatisfy({
                      isRegularFile(staging.appendingPathComponent($0), fm)
                  }) else {
                throw InstallError.invalidBundle
            }
            try Task.checkCancellation()

            // Compile `.mlpackage` -> `.mlmodelc` and delete `.mlpackage` immediately to curb peak disk use.
            try await compileAndReplace(
                package: modelPkg,
                destination: staging.appendingPathComponent(release.compiledModelName, isDirectory: true),
                compile: compile,
                fm: fm
            )
            try Task.checkCancellation()

            // Pre-compile `tokenizer.json` into mmap-friendly `tokenizer.bin` so the keyboard
            // extension never parses 10 MB of JSON under Jetsam constraints. Fail install if
            // compilation fails so `.complete` is never written without `tokenizer.bin`.
            let tokenizerJSON = staging.appendingPathComponent(LocalCleanupModelStore.tokenizerName)
            let tokenizerCache = staging.appendingPathComponent(LocalCleanupModelStore.tokenizerCacheName)
            do {
                try LocalCleanupTokenizer.buildBinaryCache(fromJSONURL: tokenizerJSON, to: tokenizerCache)
            } catch {
                throw InstallError.compileFailed("Could not build tokenizer cache: \(error.localizedDescription)")
            }

            try Data(release.sha256.utf8).write(
                to: staging.appendingPathComponent(LocalCleanupModelStore.completeMarker),
                options: .atomic
            )
            if fm.fileExists(atPath: target.path) {
                _ = try fm.replaceItemAt(target, withItemAt: staging)
            } else {
                try fm.moveItem(at: staging, to: target)
            }
            try? fm.removeItem(at: partial)
            removeLegacyVersions(in: root, keepingPartialNamed: activePartialName)
            LocalCleanupModelStore.clearKeyboardRuntimeWarmup()
            LocalCleanupModelStore.makeLoadGuard().reset()
            return target
        } catch {
            try? fm.removeItem(at: staging)
            if shouldDiscardPartial(after: error) {
                try? fm.removeItem(at: partial)
            }
            throw error
        }
    }

    /// Installs a pre-compiled local export directory (containing `model.mlmodelc` or
    /// `ClearLocalCleanup.mlmodelc`, sidecar tables, `meta.json`, and `tokenizer.json` or
    /// `tokenizer/tokenizer.json`) into the App Group container with a `tokenizer.bin` cache.
    /// Useful for local development, physical iPhone testing, and unit tests.
    @discardableResult
    public static func installFromLocalDirectory(
        _ source: URL,
        root: URL = LocalCleanupModelStore.modelsRoot,
        markerTag: String = "lfm3-1.7b-mixed84"
    ) throws -> URL {
        let fm = FileManager.default
        try LocalCleanupModelStore.prepareRoot(root)
        let target = root.appendingPathComponent(LocalCleanupModelStore.folderName, isDirectory: true)
        let staging = stagingURL(in: root)
        try? fm.removeItem(at: staging)
        try fm.createDirectory(at: staging, withIntermediateDirectories: true)

        do {
            let candidateModels = [
                LocalCleanupModelStore.fallbackCompiledModelName,
                LocalCleanupModelStore.rawExportCompiledModelName,
            ]
            guard let sourceModel = candidateModels
                .map({ source.appendingPathComponent($0, isDirectory: true) })
                .first(where: { isDirectory($0, fm) }) else {
                throw InstallError.invalidBundle
            }
            try fm.copyItem(
                at: sourceModel,
                to: staging.appendingPathComponent(LocalCleanupModelStore.fallbackCompiledModelName, isDirectory: true)
            )

            for name in LocalCleanupModelStore.sidecarFiles + [LocalCleanupModelStore.metadataName] {
                let src = source.appendingPathComponent(name)
                guard isRegularFile(src, fm) else {
                    throw InstallError.invalidBundle
                }
                try fm.copyItem(at: src, to: staging.appendingPathComponent(name))
            }

            let rootTok = source.appendingPathComponent(LocalCleanupModelStore.tokenizerName)
            let nestedTok = source
                .appendingPathComponent("tokenizer", isDirectory: true)
                .appendingPathComponent(LocalCleanupModelStore.tokenizerName)
            let srcTok: URL
            if isRegularFile(rootTok, fm) {
                srcTok = rootTok
            } else if isRegularFile(nestedTok, fm) {
                srcTok = nestedTok
            } else {
                throw InstallError.invalidBundle
            }
            let dstTok = staging.appendingPathComponent(LocalCleanupModelStore.tokenizerName)
            try fm.copyItem(at: srcTok, to: dstTok)

            let srcLicenses = source.appendingPathComponent(LocalCleanupModelStore.licensesName)
            if isRegularFile(srcLicenses, fm) {
                try fm.copyItem(at: srcLicenses, to: staging.appendingPathComponent(LocalCleanupModelStore.licensesName))
            }

            let cacheURL = staging.appendingPathComponent(LocalCleanupModelStore.tokenizerCacheName)
            try? LocalCleanupTokenizer.buildBinaryCache(fromJSONURL: dstTok, to: cacheURL)

            let marker = "\(LocalCleanupModelStore.localDevMarkerPrefix)\(markerTag)"
            try Data(marker.utf8).write(
                to: staging.appendingPathComponent(LocalCleanupModelStore.completeMarker),
                options: .atomic
            )

            if fm.fileExists(atPath: target.path) {
                _ = try fm.replaceItemAt(target, withItemAt: staging)
            } else {
                try fm.moveItem(at: staging, to: target)
            }
            LocalCleanupModelStore.clearKeyboardRuntimeWarmup()
            LocalCleanupModelStore.makeLoadGuard().reset()
            return target
        } catch {
            try? fm.removeItem(at: staging)
            throw error
        }
    }

    public static func verify(_ archive: URL, release: LocalCleanupModelStore.Release) throws {
        let got = CohereNanoModelStore.fileSize(of: archive) ?? 0
        guard got == release.bytes else {
            throw InstallError.sizeMismatch(got: got, expected: release.bytes)
        }
        guard try CohereNanoModelStore.sha256(of: archive) == release.sha256 else {
            throw InstallError.checksumMismatch
        }
    }

    public static func removePartial(
        release: LocalCleanupModelStore.Release = LocalCleanupModelStore.release,
        root: URL = LocalCleanupModelStore.modelsRoot
    ) {
        let fm = FileManager.default
        try? fm.removeItem(at: partialURL(for: release, in: root))
        try? fm.removeItem(at: stagingURL(in: root))
    }

    @discardableResult
    public static func remove(
        release: LocalCleanupModelStore.Release = LocalCleanupModelStore.release,
        root: URL = LocalCleanupModelStore.modelsRoot
    ) -> Int64 {
        let fm = FileManager.default
        let target = root.appendingPathComponent(LocalCleanupModelStore.folderName, isDirectory: true)
        let partial = partialURL(for: release, in: root)
        let staging = stagingURL(in: root)
        let freed = CohereNanoModelStore.bytesOnDisk(at: target)
            + CohereNanoModelStore.bytesOnDisk(at: staging)
            + (CohereNanoModelStore.fileSize(of: partial) ?? 0)
        try? fm.removeItem(at: target.appendingPathComponent(LocalCleanupModelStore.completeMarker))
        for url in [target, staging, partial] {
            try? fm.removeItem(at: url)
        }
        removeLegacyVersions(in: root, keepingPartialNamed: "\(release.asset).partial")
        LocalCleanupModelStore.clearANEPlanVerification()
        LocalCleanupModelStore.clearKeyboardRuntimeWarmup()
        LocalCleanupModelStore.makeLoadGuard().reset()
        return freed
    }

    /// Removes older installed local-cleanup versions (e.g. `clear-local-v1`, `clear-local-v2`)
    /// and any stale partial archives so upgrading reclaims ~1.35 GB immediately on the user's iPhone.
    public static func removeLegacyVersions(
        in root: URL = LocalCleanupModelStore.modelsRoot,
        keepingPartialNamed currentPartialName: String = "\(LocalCleanupModelStore.release.asset).partial"
    ) {
        let fm = FileManager.default
        for legacy in LocalCleanupModelStore.legacyFolderNames {
            try? fm.removeItem(at: root.appendingPathComponent(legacy, isDirectory: true))
            try? fm.removeItem(at: root.appendingPathComponent(".\(legacy).unpacking", isDirectory: true))
        }
        if let contents = try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) {
            for item in contents {
                let name = item.lastPathComponent
                if name.hasPrefix("ClearDictationLocal-") && name != currentPartialName {
                    try? fm.removeItem(at: item)
                }
            }
        }
    }

    public static func fetchArchive(
        release: LocalCleanupModelStore.Release = LocalCleanupModelStore.release,
        to partial: URL,
        session: URLSession = .shared,
        progress: @escaping @Sendable (Int64, Int64) -> Void = { _, _ in }
    ) async throws {
        guard release.isDownloadConfigured else {
            throw InstallError.releaseNotConfigured
        }
        let offset = CohereNanoModelStore.fileSize(of: partial) ?? 0
        guard offset < release.bytes else {
            progress(release.bytes, release.bytes)
            return
        }
        var request = URLRequest(url: release.downloadURL)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        if offset > 0 {
            request.setValue("bytes=\(offset)-", forHTTPHeaderField: "Range")
        }
        let writer = LocalCleanupArchiveWriter(url: partial, offset: offset, expected: release.bytes, progress: progress)
        try await writer.run(request, session: session)
    }

    private static func shouldDiscardPartial(after error: Error) -> Bool {
        if error is CohereNanoArchive.ArchiveError {
            return true
        }
        if let installError = error as? InstallError {
            switch installError {
            case .invalidBundle, .checksumMismatch, .sizeMismatch:
                return true
            case .releaseNotConfigured, .badStatus, .insufficientDiskSpace, .compileFailed:
                return false
            }
        }
        return false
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

    private static func isDirectory(_ url: URL, _ fm: FileManager) -> Bool {
        var isDir: ObjCBool = false
        return fm.fileExists(atPath: url.path, isDirectory: &isDir) && isDir.boolValue
    }

    private static func isRegularFile(_ url: URL, _ fm: FileManager) -> Bool {
        var isDir: ObjCBool = false
        return fm.fileExists(atPath: url.path, isDirectory: &isDir) && !isDir.boolValue
    }
}

private final class LocalCleanupArchiveWriter: NSObject, URLSessionDataDelegate, @unchecked Sendable {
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
    private var isCancelled = false

    init(url: URL, offset: Int64, expected: Int64, progress: @escaping @Sendable (Int64, Int64) -> Void) {
        self.url = url
        self.offset = offset
        self.expected = expected
        self.progress = progress
        if !FileManager.default.fileExists(atPath: url.path) {
            _ = FileManager.default.createFile(atPath: url.path, contents: nil)
        }
    }

    func run(_ request: URLRequest, session: URLSession) async throws {
        let task = session.dataTask(with: request)
        task.delegate = self
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                let shouldResume: Bool = lock.withLock {
                    if isCancelled { return false }
                    self.continuation = continuation
                    return true
                }
                if shouldResume {
                    task.resume()
                } else {
                    continuation.resume(throwing: CancellationError())
                }
            }
        } onCancel: {
            lock.withLock { isCancelled = true }
            task.cancel()
        }
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void
    ) {
        let httpResponse = response as? HTTPURLResponse
        let status = httpResponse?.statusCode ?? (response.url?.isFileURL == true ? 200 : 0)
        let contentRange = httpResponse?.value(forHTTPHeaderField: "Content-Range")
        let opened: (Bool, Int64) = lock.withLock {
            guard status == 200 || status == 206 else {
                failure = LocalCleanupInstaller.InstallError.badStatus(status)
                return (false, 0)
            }
            let start: Int64
            if status == 206 {
                guard offset > 0, let contentRange, contentRange.hasPrefix("bytes \(offset)-") else {
                    failure = LocalCleanupInstaller.InstallError.badStatus(416)
                    return (false, 0)
                }
                start = offset
            } else {
                start = 0
            }
            do {
                let handle = try FileHandle(forWritingTo: url)
                try handle.truncate(atOffset: UInt64(start))
                _ = try handle.seekToEnd()
                written = start
                lastReported = start
                self.handle = handle
                return (true, start)
            } catch {
                failure = error
                return (false, 0)
            }
        }
        if opened.0 && opened.1 > 0 {
            progress(opened.1, expected)
        }
        completionHandler(opened.0 ? .allow : .cancel)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        let (report, shouldCancel): (Int64?, Bool) = lock.withLock {
            guard failure == nil, let handle else { return (nil, false) }
            let next = written + Int64(data.count)
            guard next <= expected else {
                failure = LocalCleanupInstaller.InstallError.sizeMismatch(got: next, expected: expected)
                try? handle.close()
                self.handle = nil
                return (nil, true)
            }
            do {
                try handle.write(contentsOf: data)
            } catch {
                failure = error
                try? handle.close()
                self.handle = nil
                return (nil, true)
            }
            written = next
            let step = max(Int64(1), expected / 200)
            guard written - lastReported >= step || written == expected else { return (nil, false) }
            lastReported = written
            return (written, false)
        }
        if shouldCancel {
            dataTask.cancel()
        } else if let report {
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

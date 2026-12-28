import CryptoKit
import Foundation
import Testing
import zlib
@testable import ClearDictationKit

@Suite("CohereNanoArchive & CohereNanoInstaller")
struct CohereNanoArchiveAndInstallerTests {
    private struct SyntheticEntry {
        let name: String
        let payload: Data
        let compressed: Bool
        let crcOverride: UInt32?
        let externalAttributes: UInt32

        init(
            name: String,
            payload: Data = Data(),
            compressed: Bool = false,
            crcOverride: UInt32? = nil,
            externalAttributes: UInt32 = 0
        ) {
            self.name = name
            self.payload = payload
            self.compressed = compressed
            self.crcOverride = crcOverride
            self.externalAttributes = externalAttributes
        }
    }

    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("cleardictation-archive-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func crc32(_ data: Data) -> UInt32 {
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return UInt32(zlib.crc32(0, nil, 0)) }
            return UInt32(zlib.crc32(0, base.assumingMemoryBound(to: Bytef.self), uInt(data.count)))
        }
    }

    private func rawDeflate(_ data: Data) throws -> Data {
        var stream = z_stream()
        let status = deflateInit2_(
            &stream,
            Z_DEFAULT_COMPRESSION,
            Z_DEFLATED,
            -MAX_WBITS,
            8,
            Z_DEFAULT_STRATEGY,
            ZLIB_VERSION,
            Int32(MemoryLayout<z_stream>.size)
        )
        #expect(status == Z_OK)
        defer { deflateEnd(&stream) }

        var output = Data(count: max(64, data.count + 64))
        var outCount = 0
        try data.withUnsafeBytes { srcRaw in
            stream.next_in = UnsafeMutablePointer(mutating: srcRaw.baseAddress?.assumingMemoryBound(to: Bytef.self))
            stream.avail_in = uInt(data.count)
            try output.withUnsafeMutableBytes { dstRaw in
                stream.next_out = dstRaw.baseAddress?.assumingMemoryBound(to: Bytef.self)
                stream.avail_out = uInt(dstRaw.count)
                let rc = deflate(&stream, Z_FINISH)
                guard rc == Z_STREAM_END else {
                    throw NSError(domain: "zlib", code: Int(rc))
                }
                outCount = Int(stream.total_out)
            }
        }
        return output.prefix(outCount)
    }

    private func appendU16(_ data: inout Data, _ v: UInt16) {
        var le = v.littleEndian
        data.append(contentsOf: withUnsafeBytes(of: &le) { Data($0) })
    }

    private func appendU32(_ data: inout Data, _ v: UInt32) {
        var le = v.littleEndian
        data.append(contentsOf: withUnsafeBytes(of: &le) { Data($0) })
    }

    private func buildZip(entries: [SyntheticEntry]) throws -> Data {
        var archive = Data()
        var central = Data()

        for entry in entries {
            let nameBytes = Data(entry.name.utf8)
            let method: UInt16 = entry.compressed ? 8 : 0
            let body = entry.compressed ? try rawDeflate(entry.payload) : entry.payload
            let crc = entry.crcOverride ?? crc32(entry.payload)
            let localOffset = UInt32(archive.count)

            // Local file header
            appendU32(&archive, 0x0403_4b50)
            appendU16(&archive, 20)
            appendU16(&archive, 0)
            appendU16(&archive, method)
            appendU16(&archive, 0)
            appendU16(&archive, 0)
            appendU32(&archive, crc)
            appendU32(&archive, UInt32(body.count))
            appendU32(&archive, UInt32(entry.payload.count))
            appendU16(&archive, UInt16(nameBytes.count))
            appendU16(&archive, 0)
            archive.append(nameBytes)
            archive.append(body)

            // Central directory header
            appendU32(&central, 0x0201_4b50)
            appendU16(&central, (3 << 8) | 20) // Unix made-by
            appendU16(&central, 20)
            appendU16(&central, 0)
            appendU16(&central, method)
            appendU16(&central, 0)
            appendU16(&central, 0)
            appendU32(&central, crc)
            appendU32(&central, UInt32(body.count))
            appendU32(&central, UInt32(entry.payload.count))
            appendU16(&central, UInt16(nameBytes.count))
            appendU16(&central, 0)
            appendU16(&central, 0)
            appendU16(&central, 0)
            appendU16(&central, 0)
            appendU32(&central, entry.externalAttributes)
            appendU32(&central, localOffset)
            central.append(nameBytes)
        }

        let cdOffset = UInt32(archive.count)
        archive.append(central)

        // End of central directory
        appendU32(&archive, 0x0605_4b50)
        appendU16(&archive, 0)
        appendU16(&archive, 0)
        appendU16(&archive, UInt16(entries.count))
        appendU16(&archive, UInt16(entries.count))
        appendU32(&archive, UInt32(central.count))
        appendU32(&archive, cdOffset)
        appendU16(&archive, 0)

        return archive
    }

    @Test("CohereNanoArchive unpacks stored & deflated files safely and rejects traversal, symlinks, bad CRC, and limits")
    func archiveSecurityAndIntegrity() throws {
        let tmp = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tmp) }

        // 1. Happy path: stored + raw deflated entries under allowed roots (and Int.max entries limit does not overflow).
        let storedText = Data("hello stored".utf8)
        let deflatedText = Data(String(repeating: "ClearDictation deflate payload ", count: 20).utf8)
        let goodZipURL = tmp.appendingPathComponent("good.zip")
        try buildZip(entries: [
            SyntheticEntry(name: "rootA/", payload: Data()),
            SyntheticEntry(name: "rootA/stored.txt", payload: storedText, compressed: false),
            SyntheticEntry(name: "rootA/deflated.txt", payload: deflatedText, compressed: true),
        ]).write(to: goodZipURL)

        let outGood = tmp.appendingPathComponent("out-good", isDirectory: true)
        try FileManager.default.createDirectory(at: outGood, withIntermediateDirectories: true)
        try CohereNanoArchive.unpack(
            archive: goodZipURL,
            destination: outGood,
            roots: ["rootA"],
            limits: CohereNanoArchive.Limits(entries: Int.max, bytes: 1 << 20)
        )
        #expect(try Data(contentsOf: outGood.appendingPathComponent("rootA/stored.txt")) == storedText)
        #expect(try Data(contentsOf: outGood.appendingPathComponent("rootA/deflated.txt")) == deflatedText)

        // 2. Rejects Zip Slip traversal (`..`), backslash, and entries outside permitted roots.
        for badPath in ["rootA/../escape.txt", "/etc/passwd", "rootA/sub\\evil.txt", "outside/file.txt"] {
            let badZip = tmp.appendingPathComponent("bad-\(UUID().uuidString).zip")
            try buildZip(entries: [SyntheticEntry(name: badPath, payload: Data("x".utf8))]).write(to: badZip)
            let dest = tmp.appendingPathComponent("dest-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: dest, withIntermediateDirectories: true)
            #expect(throws: CohereNanoArchive.ArchiveError.self) {
                try CohereNanoArchive.unpack(
                    archive: badZip,
                    destination: dest,
                    roots: ["rootA"],
                    limits: CohereNanoArchive.Limits(entries: 16, bytes: 1 << 20)
                )
            }
        }

        // 3. Rejects Unix symlinks (`S_IFLNK = 0o120000` in upper 16 bits of external attributes).
        let symlinkZip = tmp.appendingPathComponent("symlink.zip")
        try buildZip(entries: [
            SyntheticEntry(
                name: "rootA/link",
                payload: Data("/etc/passwd".utf8),
                externalAttributes: UInt32(0o120777) << 16
            ),
        ]).write(to: symlinkZip)
        let destSym = tmp.appendingPathComponent("dest-sym", isDirectory: true)
        try FileManager.default.createDirectory(at: destSym, withIntermediateDirectories: true)
        #expect(throws: CohereNanoArchive.ArchiveError.self) {
            try CohereNanoArchive.unpack(
                archive: symlinkZip,
                destination: destSym,
                roots: ["rootA"],
                limits: CohereNanoArchive.Limits(entries: 16, bytes: 1 << 20)
            )
        }

        // 4. Rejects CRC-32 mismatch.
        let crcZip = tmp.appendingPathComponent("badcrc.zip")
        try buildZip(entries: [
            SyntheticEntry(name: "rootA/file.bin", payload: Data("abc".utf8), crcOverride: 0xDEAD_BEEF),
        ]).write(to: crcZip)
        let destCRC = tmp.appendingPathComponent("dest-crc", isDirectory: true)
        try FileManager.default.createDirectory(at: destCRC, withIntermediateDirectories: true)
        #expect(throws: CohereNanoArchive.ArchiveError.self) {
            try CohereNanoArchive.unpack(
                archive: crcZip,
                destination: destCRC,
                roots: ["rootA"],
                limits: CohereNanoArchive.Limits(entries: 16, bytes: 1 << 20)
            )
        }

        // 5. Rejects entry-count and total-byte caps.
        let destLimit = tmp.appendingPathComponent("dest-limit", isDirectory: true)
        try FileManager.default.createDirectory(at: destLimit, withIntermediateDirectories: true)
        #expect(throws: CohereNanoArchive.ArchiveError.self) {
            try CohereNanoArchive.unpack(
                archive: goodZipURL,
                destination: destLimit,
                roots: ["rootA"],
                limits: CohereNanoArchive.Limits(entries: 1, bytes: 1 << 20)
            )
        }
        #expect(throws: CohereNanoArchive.ArchiveError.self) {
            try CohereNanoArchive.unpack(
                archive: goodZipURL,
                destination: destLimit,
                roots: ["rootA"],
                limits: CohereNanoArchive.Limits(entries: 16, bytes: 32)
            )
        }
    }

    @Test("CohereNanoInstaller verifies SHA-256, atomically installs valid bundle, rejects directory required file, and cleans up")
    func installerEndToEndAndValidation() async throws {
        let tmp = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tmp) }

        var validEntries: [SyntheticEntry] = [
            SyntheticEntry(name: "\(CohereNanoModelStore.encoderPackageName)/"),
            SyntheticEntry(name: "\(CohereNanoModelStore.encoderPackageName)/Manifest.json", payload: Data("{}".utf8)),
            SyntheticEntry(name: "\(CohereNanoModelStore.decoderPackageName)/"),
            SyntheticEntry(name: "\(CohereNanoModelStore.decoderPackageName)/Manifest.json", payload: Data("{}".utf8)),
        ]
        for file in CohereNanoModelStore.requiredFiles {
            validEntries.append(SyntheticEntry(name: file, payload: Data("payload-\(file)".utf8), compressed: true))
        }
        let zipData = try buildZip(entries: validEntries)
        let digest = SHA256.hash(data: zipData).map { String(format: "%02x", $0) }.joined()
        let release = CohereNanoModelStore.Release(
            tag: "test-v1",
            asset: "test-bundle.zip",
            bytes: Int64(zipData.count),
            sha256: digest
        )

        let root = tmp.appendingPathComponent("models", isDirectory: true)
        let target = try await CohereNanoInstaller.install(
            release: release,
            root: root,
            fetch: { partialURL in
                try zipData.write(to: partialURL, options: .atomic)
            },
            compile: { packageURL in
                let compiled = tmp.appendingPathComponent("compiled-\(UUID().uuidString).mlmodelc", isDirectory: true)
                try FileManager.default.createDirectory(at: compiled, withIntermediateDirectories: true)
                try Data("compiled:\(packageURL.lastPathComponent)".utf8).write(
                    to: compiled.appendingPathComponent("model.mil")
                )
                return compiled
            }
        )

        #expect(CohereNanoModelStore.installed(in: target, release: release, requiresMarker: true) != nil)
        #expect(!FileManager.default.fileExists(atPath: CohereNanoInstaller.partialURL(for: release, in: root).path))

        // Leftover partial file is cleaned up if install() is called when already installed.
        let strayPartial = CohereNanoInstaller.partialURL(for: release, in: root)
        try Data("stray".utf8).write(to: strayPartial)
        _ = try await CohereNanoInstaller.install(release: release, root: root, fetch: { _ in Issue.record("Should not refetch") })
        #expect(!FileManager.default.fileExists(atPath: strayPartial.path))

        // Remove cleans up installed directory completely.
        let freed = CohereNanoInstaller.remove(release: release, root: root)
        #expect(freed > 0)
        #expect(CohereNanoModelStore.installed(in: target, release: release, requiresMarker: true) == nil)

        // Rejects archive where a required file is a directory instead of a regular file.
        var dirBugEntries: [SyntheticEntry] = [
            SyntheticEntry(name: "\(CohereNanoModelStore.encoderPackageName)/"),
            SyntheticEntry(name: "\(CohereNanoModelStore.encoderPackageName)/Manifest.json", payload: Data("{}".utf8)),
            SyntheticEntry(name: "\(CohereNanoModelStore.decoderPackageName)/"),
            SyntheticEntry(name: "\(CohereNanoModelStore.decoderPackageName)/Manifest.json", payload: Data("{}".utf8)),
        ]
        for file in CohereNanoModelStore.requiredFiles {
            if file == CohereNanoModelStore.tokenizerName {
                dirBugEntries.append(SyntheticEntry(name: "\(file)/"))
            } else {
                dirBugEntries.append(SyntheticEntry(name: file, payload: Data("ok".utf8)))
            }
        }
        let dirBugZip = try buildZip(entries: dirBugEntries)
        let dirBugDigest = SHA256.hash(data: dirBugZip).map { String(format: "%02x", $0) }.joined()
        let dirBugRelease = CohereNanoModelStore.Release(
            tag: "test-bad",
            asset: "bad-bundle.zip",
            bytes: Int64(dirBugZip.count),
            sha256: dirBugDigest
        )
        await #expect(throws: CohereNanoInstaller.InstallError.invalidBundle) {
            _ = try await CohereNanoInstaller.install(
                release: dirBugRelease,
                root: root,
                fetch: { partialURL in try dirBugZip.write(to: partialURL) },
                compile: { _ in fatalError("Should not reach compile") }
            )
        }
        // Invalid bundle must discard its corrupt partial file.
        #expect(!FileManager.default.fileExists(atPath: CohereNanoInstaller.partialURL(for: dirBugRelease, in: root).path))
    }

    @Test("Jetsam memory gate rejects footprint > 0 with available == 0 and LoadGuard does not misattribute prior-build crashes")
    func jetsamZeroAvailableAndLoadGuardBuildIsolation() {
        let mb: UInt64 = 1 << 20

        // Real iPhone at/over Jetsam limit (`footprint > 0, available == 0`) MUST be rejected.
        let jetsamExhausted = CohereNanoModelStore.KeyboardMemorySnapshot(
            footprint: 140 * mb,
            available: 0,
            neural: 0
        )
        #expect(CohereNanoModelStore.allowsKeyboardModelLoad(snapshot: jetsamExhausted) == false)
        #expect(CohereNanoModelStore.allowsKeyboardTranscription(audioSeconds: 5, snapshot: jetsamExhausted) == false)

        // All-zero telemetry (macOS / Simulator) stays permitted.
        let simulatorSnapshot = CohereNanoModelStore.KeyboardMemorySnapshot(footprint: 0, available: 0, neural: 0)
        #expect(CohereNanoModelStore.allowsKeyboardModelLoad(snapshot: simulatorSnapshot) == true)
        #expect(CohereNanoModelStore.allowsKeyboardTranscription(audioSeconds: 5, snapshot: simulatorSnapshot) == true)

        // Prior build's interrupted load must NOT trip lockout on a freshly installed build.
        let prefix = "test.cleardictation.buildIsolation.\(UUID().uuidString)"
        let oldBuild = CohereNanoLoadGuard(suiteName: nil, keyPrefix: prefix, build: "22")
        defer { oldBuild.reset() }
        oldBuild.beginLoad()
        oldBuild.noteLaunch() // strike 1 on build 22
        oldBuild.beginLoad()  // strike 2 in-flight on build 22 before user updates to build 23

        let newBuild = CohereNanoLoadGuard(suiteName: nil, keyPrefix: prefix, build: "23")
        newBuild.noteLaunch()
        #expect(newBuild.lastLoadWasInterrupted == false)

        // ANE verification token varies across OS versions.
        let tokenA = CohereNanoModelStore.aneVerificationToken(for: "sha-1", osVersion: "Version 27.2 (Build A)")
        let tokenB = CohereNanoModelStore.aneVerificationToken(for: "sha-1", osVersion: "Version 27.3 (Build B)")
        #expect(tokenA != tokenB)
    }

    private func appendU64(_ data: inout Data, _ v: UInt64) {
        var le = v.littleEndian
        data.append(contentsOf: withUnsafeBytes(of: &le) { Data($0) })
    }

    private func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// Builds a valid Core ML MIL `weight.bin` containing one INT8 embedding blob (`dtype=4`)
    /// and one FP16 scale blob (`dtype=1`) with 24-byte `0xDEAD_BEEF` metadata headers.
    private func makeSyntheticWeightBin(
        embedPayload: Data,
        scalePayload: Data
    ) -> (data: Data, dataMetaOffset: UInt64, scaleMetaOffset: UInt64) {
        var bin = Data(repeating: 0, count: 64) // 64-byte MIL weight file header placeholder
        let dataMetaOffset = UInt64(bin.count)
        let dataPayloadOffset = dataMetaOffset + 64
        appendU32(&bin, 0xDEAD_BEEF)
        appendU32(&bin, 4) // INT8
        appendU64(&bin, UInt64(embedPayload.count))
        appendU64(&bin, dataPayloadOffset)
        bin.append(Data(repeating: 0, count: 40)) // pad metadata block to 64 bytes
        bin.append(embedPayload)

        let scaleMetaOffset = UInt64(bin.count)
        let scalePayloadOffset = scaleMetaOffset + 64
        appendU32(&bin, 0xDEAD_BEEF)
        appendU32(&bin, 1) // FP16
        appendU64(&bin, UInt64(scalePayload.count))
        appendU64(&bin, scalePayloadOffset)
        bin.append(Data(repeating: 0, count: 40))
        bin.append(scalePayload)

        return (bin, dataMetaOffset, scaleMetaOffset)
    }

    private func makeSyntheticBundleZip(
        embedPayload: Data? = nil,
        scalePayload: Data? = nil,
        manifestOverride: Data? = nil
    ) throws -> (zipData: Data, release: CohereNanoModelStore.Release) {
        var entries: [SyntheticEntry] = [
            SyntheticEntry(name: "\(CohereNanoModelStore.encoderPackageName)/"),
            SyntheticEntry(name: "\(CohereNanoModelStore.encoderPackageName)/Manifest.json", payload: Data("{}".utf8)),
            SyntheticEntry(name: "\(CohereNanoModelStore.decoderPackageName)/"),
            SyntheticEntry(name: "\(CohereNanoModelStore.decoderPackageName)/Manifest.json", payload: Data("{}".utf8)),
        ]

        let useDedup = (embedPayload != nil && scalePayload != nil) || manifestOverride != nil
        if let embedPayload, let scalePayload {
            let (weightBin, dataMetaOff, scaleMetaOff) = makeSyntheticWeightBin(
                embedPayload: embedPayload,
                scalePayload: scalePayload
            )
            entries.append(
                SyntheticEntry(
                    name: "\(CohereNanoModelStore.decoderPackageName)/Data/com.apple.CoreML/weights/weight.bin",
                    payload: weightBin
                )
            )
            let manifestData: Data
            if let manifestOverride {
                manifestData = manifestOverride
            } else {
                let rows = scalePayload.count / 2
                let hidden = embedPayload.count / max(1, rows)
                let manifestJSON = """
                {
                  "version": 1,
                  "source": "\(CohereNanoModelStore.decoderPackageName)/Data/com.apple.CoreML/weights/weight.bin",
                  "embed_dtype": "int8",
                  "blob_dtype_code": 4,
                  "vocab_size": \(rows),
                  "hidden_size": \(hidden),
                  "embed_bytes": \(embedPayload.count),
                  "scale_bytes": \(scalePayload.count),
                  "expected_embed_sha256": "\(sha256Hex(embedPayload))",
                  "expected_scales_sha256": "\(sha256Hex(scalePayload))",
                  "chunks": [
                    {
                      "rows": \(rows),
                      "data_meta_offset": \(dataMetaOff),
                      "scale_meta_offset": \(scaleMetaOff)
                    }
                  ]
                }
                """
                manifestData = Data(manifestJSON.utf8)
            }
            entries.append(SyntheticEntry(name: CohereNanoModelStore.embedDedupManifestName, payload: manifestData))
        }

        for file in CohereNanoModelStore.requiredFiles {
            if useDedup && (file == CohereNanoModelStore.embedTokensName || file == CohereNanoModelStore.embedScalesName) {
                continue
            }
            entries.append(SyntheticEntry(name: file, payload: Data("payload-\(file)".utf8), compressed: true))
        }

        let zipData = try buildZip(entries: entries)
        let release = CohereNanoModelStore.Release(
            tag: "test-v2-\(UUID().uuidString.prefix(8))",
            asset: "CohereTranscribe2Nano-v2-test-\(UUID().uuidString.prefix(6)).zip",
            bytes: Int64(zipData.count),
            sha256: sha256Hex(zipData)
        )
        return (zipData, release)
    }

    @Test("CohereNanoInstaller extracts deduplicated embeddings from weight.bin and enforces SHA-256 and chunk bounds")
    func dedupEmbeddingExtractionAndValidation() async throws {
        let tmp = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tmp) }
        let root = tmp.appendingPathComponent("models", isDirectory: true)

        // 1. Happy path: extract 16 rows x 32 hidden INT8 embeddings + 16 FP16 scales from weight.bin.
        let embedBytes = Data((0..<(16 * 32)).map { UInt8(($0 * 7) & 0xFF) })
        let scaleBytes = Data((0..<(16 * 2)).map { UInt8(($0 * 13 + 3) & 0xFF) })
        let (goodZip, goodRelease) = try makeSyntheticBundleZip(embedPayload: embedBytes, scalePayload: scaleBytes)

        let target = try await CohereNanoInstaller.install(
            release: goodRelease,
            root: root,
            fetch: { try goodZip.write(to: $0, options: .atomic) },
            compile: { pkg in
                let compiled = tmp.appendingPathComponent("compiled-\(UUID().uuidString).mlmodelc", isDirectory: true)
                try FileManager.default.createDirectory(at: compiled, withIntermediateDirectories: true)
                try Data("compiled:\(pkg.lastPathComponent)".utf8).write(to: compiled.appendingPathComponent("model.mil"))
                return compiled
            }
        )

        let installed = try #require(CohereNanoModelStore.installed(in: target, release: goodRelease, requiresMarker: true))
        #expect(try Data(contentsOf: installed.embedTokens) == embedBytes)
        #expect(try Data(contentsOf: installed.embedScales) == scaleBytes)
        #expect(!FileManager.default.fileExists(atPath: target.appendingPathComponent(CohereNanoModelStore.embedDedupManifestName).path))

        // 2. Tampered expected_embed_sha256 fails with checksumMismatch and discards corrupt partial.
        let (_, dataOff, scaleOff) = makeSyntheticWeightBin(embedPayload: embedBytes, scalePayload: scaleBytes)
        let badSHAManifest = Data("""
        {
          "version": 1,
          "source": "\(CohereNanoModelStore.decoderPackageName)/Data/com.apple.CoreML/weights/weight.bin",
          "embed_dtype": "int8",
          "blob_dtype_code": 4,
          "vocab_size": 16,
          "hidden_size": 32,
          "embed_bytes": \(embedBytes.count),
          "scale_bytes": \(scaleBytes.count),
          "expected_embed_sha256": "\(String(repeating: "0", count: 64))",
          "expected_scales_sha256": "\(sha256Hex(scaleBytes))",
          "chunks": [{"rows": 16, "data_meta_offset": \(dataOff), "scale_meta_offset": \(scaleOff)}]
        }
        """.utf8)
        let rootBadSHA = tmp.appendingPathComponent("models-bad-sha", isDirectory: true)
        let (badSHAZip, badSHARelease) = try makeSyntheticBundleZip(
            embedPayload: embedBytes,
            scalePayload: scaleBytes,
            manifestOverride: badSHAManifest
        )
        await #expect(throws: CohereNanoInstaller.InstallError.checksumMismatch) {
            _ = try await CohereNanoInstaller.install(
                release: badSHARelease,
                root: rootBadSHA,
                fetch: { try badSHAZip.write(to: $0, options: .atomic) },
                compile: { _ in fatalError("Should not compile on SHA mismatch") }
            )
        }
        #expect(!FileManager.default.fileExists(atPath: CohereNanoInstaller.partialURL(for: badSHARelease, in: rootBadSHA).path))

        // 3. Non-positive chunk rows fail with invalidBundle.
        let badRowsManifest = Data("""
        {
          "version": 1,
          "source": "\(CohereNanoModelStore.decoderPackageName)/Data/com.apple.CoreML/weights/weight.bin",
          "embed_dtype": "int8",
          "blob_dtype_code": 4,
          "vocab_size": 16,
          "hidden_size": 32,
          "chunks": [{"rows": -16, "data_meta_offset": \(dataOff), "scale_meta_offset": \(scaleOff)}]
        }
        """.utf8)
        let rootBadRows = tmp.appendingPathComponent("models-bad-rows", isDirectory: true)
        let (badRowsZip, badRowsRelease) = try makeSyntheticBundleZip(
            embedPayload: embedBytes,
            scalePayload: scaleBytes,
            manifestOverride: badRowsManifest
        )
        await #expect(throws: CohereNanoInstaller.InstallError.invalidBundle) {
            _ = try await CohereNanoInstaller.install(
                release: badRowsRelease,
                root: rootBadRows,
                fetch: { try badRowsZip.write(to: $0, options: .atomic) },
                compile: { _ in fatalError("Should not compile on invalid chunk rows") }
            )
        }
    }

    @Test("CohereNanoInstaller migrates cohere-nano-v1 cleanly, supports removeLegacyOnly, purges abandoned staging, and reclaims v1 on tight storage")
    func legacyMigrationAndLowStorageUpgrade() async throws {
        let tmp = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tmp) }
        let fm = FileManager.default

        let (v2Zip, v2Release) = try makeSyntheticBundleZip()
        let stubCompile: (URL) async throws -> URL = { pkg in
            let compiled = tmp.appendingPathComponent("compiled-\(UUID().uuidString).mlmodelc", isDirectory: true)
            try fm.createDirectory(at: compiled, withIntermediateDirectories: true)
            try Data("compiled:\(pkg.lastPathComponent)".utf8).write(to: compiled.appendingPathComponent("model.mil"))
            return compiled
        }

        // 1. removeLegacyOnly deletes cohere-nano-v1 + stale v1 partial while preserving active v2 partial.
        let rootLegacy = tmp.appendingPathComponent("models-legacy-only", isDirectory: true)
        let legacyDir = rootLegacy.appendingPathComponent("cohere-nano-v1", isDirectory: true)
        try fm.createDirectory(at: legacyDir, withIntermediateDirectories: true)
        try Data(repeating: 0xAA, count: 4096).write(to: legacyDir.appendingPathComponent("old.bin"))
        let staleV1Partial = rootLegacy.appendingPathComponent("CohereTranscribe2Nano-v1-int8.zip.partial")
        try Data(repeating: 0xBB, count: 1024).write(to: staleV1Partial)
        let activeV2Partial = CohereNanoInstaller.partialURL(for: v2Release, in: rootLegacy)
        try Data(repeating: 0xCC, count: 512).write(to: activeV2Partial)

        #expect(CohereNanoModelStore.hasLegacyInstall(in: rootLegacy) == true)
        let legacyFreed = CohereNanoInstaller.removeLegacyOnly(release: v2Release, root: rootLegacy)
        #expect(legacyFreed == 5120)
        #expect(CohereNanoModelStore.hasLegacyInstall(in: rootLegacy) == false)
        #expect(!fm.fileExists(atPath: legacyDir.path))
        #expect(!fm.fileExists(atPath: staleV1Partial.path))
        #expect(fm.fileExists(atPath: activeV2Partial.path))

        // 2. Ample space: failed install preserves cohere-nano-v1; successful install atomically reclaims it.
        let rootSwap = tmp.appendingPathComponent("models-swap", isDirectory: true)
        let swapLegacy = rootSwap.appendingPathComponent("cohere-nano-v1", isDirectory: true)
        try fm.createDirectory(at: swapLegacy, withIntermediateDirectories: true)
        try Data(repeating: 0x11, count: 2048).write(to: swapLegacy.appendingPathComponent("v1.bin"))
        let abandonedStaging = rootSwap.appendingPathComponent(".\(CohereNanoModelStore.folderName).unpacking", isDirectory: true)
        try fm.createDirectory(at: abandonedStaging, withIntermediateDirectories: true)
        try Data("stale".utf8).write(to: abandonedStaging.appendingPathComponent("leftover.tmp"))

        var stagingPurgedBeforeSpaceCheck = false
        await #expect(throws: CohereNanoInstaller.InstallError.badStatus(503)) {
            _ = try await CohereNanoInstaller.install(
                release: v2Release,
                root: rootSwap,
                fetch: { _ in throw CohereNanoInstaller.InstallError.badStatus(503) },
                compile: stubCompile,
                freeDiskSpace: { _ in
                    stagingPurgedBeforeSpaceCheck = !fm.fileExists(atPath: abandonedStaging.path)
                    return CohereNanoInstaller.freeSpaceNeeded + 10_000
                }
            )
        }
        #expect(stagingPurgedBeforeSpaceCheck == true)
        #expect(CohereNanoModelStore.hasLegacyInstall(in: rootSwap) == true)

        _ = try await CohereNanoInstaller.install(
            release: v2Release,
            root: rootSwap,
            fetch: { try v2Zip.write(to: $0, options: .atomic) },
            compile: stubCompile,
            freeDiskSpace: { _ in CohereNanoInstaller.freeSpaceNeeded + 10_000 }
        )
        #expect(CohereNanoModelStore.hasLegacyInstall(in: rootSwap) == false)
        #expect(CohereNanoModelStore.installed(in: rootSwap.appendingPathComponent(CohereNanoModelStore.folderName), release: v2Release) != nil)

        // 3. Tight storage: if free + legacy >= freeSpaceNeeded, installer reclaims v1 up front and succeeds;
        //    if still insufficient, throws insufficientDiskSpace and preserves v1.
        let rootTight = tmp.appendingPathComponent("models-tight", isDirectory: true)
        let tightLegacy = rootTight.appendingPathComponent("cohere-nano-v1", isDirectory: true)
        try fm.createDirectory(at: tightLegacy, withIntermediateDirectories: true)
        try Data(repeating: 0x22, count: 8192).write(to: tightLegacy.appendingPathComponent("v1.bin"))

        await #expect(throws: CohereNanoInstaller.InstallError.insufficientDiskSpace(
            needed: CohereNanoInstaller.freeSpaceNeeded,
            available: CohereNanoInstaller.freeSpaceNeeded - 100_000
        )) {
            _ = try await CohereNanoInstaller.install(
                release: v2Release,
                root: rootTight,
                fetch: { try v2Zip.write(to: $0, options: .atomic) },
                compile: stubCompile,
                freeDiskSpace: { _ in CohereNanoInstaller.freeSpaceNeeded - 100_000 }
            )
        }
        #expect(CohereNanoModelStore.hasLegacyInstall(in: rootTight) == true)

        // A saved partial counts toward the space already covered.
        let rootPartial = tmp.appendingPathComponent("models-partial", isDirectory: true)
        try fm.createDirectory(at: rootPartial, withIntermediateDirectories: true)
        try Data([1]).write(to: CohereNanoInstaller.partialURL(for: v2Release, in: rootPartial))
        await #expect(throws: CohereNanoInstaller.InstallError.insufficientDiskSpace(
            needed: CohereNanoInstaller.freeSpaceNeeded,
            available: CohereNanoInstaller.freeSpaceNeeded - 99
        )) {
            _ = try await CohereNanoInstaller.install(
                release: v2Release,
                root: rootPartial,
                fetch: { _ in Issue.record("Should not fetch without enough space") },
                compile: stubCompile,
                freeDiskSpace: { _ in CohereNanoInstaller.freeSpaceNeeded - 100 }
            )
        }

        _ = try await CohereNanoInstaller.install(
            release: v2Release,
            root: rootTight,
            fetch: { try v2Zip.write(to: $0, options: .atomic) },
            compile: stubCompile,
            freeDiskSpace: { _ in CohereNanoInstaller.freeSpaceNeeded - 4096 }
        )
        #expect(CohereNanoModelStore.hasLegacyInstall(in: rootTight) == false)
        #expect(CohereNanoModelStore.installed(in: rootTight.appendingPathComponent(CohereNanoModelStore.folderName), release: v2Release) != nil)
    }

    @Test("Low-storage messages show the extra space needed, rounded up")
    func lowStorageMessages() {
        let speech = CohereNanoInstaller.InstallError.insufficientDiskSpace(needed: 1_200_000_000, available: 1_050_000_000)
        let cleanup = LocalCleanupInstaller.InstallError.insufficientDiskSpace(needed: 3_000_000_000, available: 2_999_999_999)
        let shown = { (bytes: Int64) in ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file) }
        #expect(speech.errorDescription == "Free up about \(shown(200_000_000)) more to install Clear Speech.")
        #expect(cleanup.errorDescription == "Free up about \(shown(100_000_000)) more to install Clear Cleanup.")
    }

    #if os(macOS)
    private static var liveV2FixturesDir: URL {
        if let env = ProcessInfo.processInfo.environment["CLEARDICTATION_COHERE_V2_DIR"], !env.isEmpty {
            return URL(fileURLWithPath: env, isDirectory: true)
        }
        return URL(fileURLWithPath: "/Users/shamirwehbe/Developer/ml/cleardictation-model/experiments/cohere_own", isDirectory: true)
    }

    private static var hasLiveV2Fixtures: Bool {
        let base = liveV2FixturesDir
        let fm = FileManager.default
        let zip = base.appendingPathComponent("release_cohere_nano_v2/\(CohereNanoModelStore.release.asset)")
        let enWav = base.appendingPathComponent("hf_cohere_nano/tests/audio/en_us-1671__row_000110.wav")
        let esWav = base.appendingPathComponent("hf_cohere_nano/tests/audio/es_419-1664__row_000265.wav")
        return fm.fileExists(atPath: zip.path)
            && fm.fileExists(atPath: enWav.path)
            && fm.fileExists(atPath: esWav.path)
    }

    @Test(
        "Live cohere-nano-v2 ZIP install, dedup, ANE compute plan, Mel parity, and EN/ES transcription",
        .enabled(if: CohereNanoArchiveAndInstallerTests.hasLiveV2Fixtures)
    )
    func liveV2ReleaseInstallAndTranscription() async throws {
        let base = Self.liveV2FixturesDir
        let zipURL = base.appendingPathComponent("release_cohere_nano_v2/\(CohereNanoModelStore.release.asset)")
        let enWav = base.appendingPathComponent("hf_cohere_nano/tests/audio/en_us-1671__row_000110.wav")
        let esWav = base.appendingPathComponent("hf_cohere_nano/tests/audio/es_419-1664__row_000265.wav")

        let tmp = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tmp) }
        let root = tmp.appendingPathComponent("SpeechModels", isDirectory: true)

        let target = try await CohereNanoInstaller.install(
            release: CohereNanoModelStore.release,
            root: root,
            fetch: { partialURL in
                try FileManager.default.copyItem(at: zipURL, to: partialURL)
            }
        )
        let installed = try #require(CohereNanoModelStore.installed(in: target, release: CohereNanoModelStore.release, requiresMarker: true))

        // Verify MLComputePlan confirms ANE placement on the compiled v2 encoder.
        let plan = await NeuralEngineComputePlanInspector.verifyCohereEncoder(at: installed.encoder)
        #expect(plan == .supported)

        // Verify Mel DSP parity against PyTorch reference if present.
        let refMelEN = base.appendingPathComponent("ref_mel_en.f32")
        if FileManager.default.fileExists(atPath: refMelEN.path) {
            let filters = try CohereNanoFrontend.loadTransposedMelFilters(from: installed.melFilters)
            let samples = try CohereNanoFrontend.loadAudio16kMono(from: enWav)
            let (mel, validFrames) = CohereNanoFrontend.extractMel(samples: samples[...], melFiltersTransposed: filters)
            let refData = try Data(contentsOf: refMelEN)
            let refCount = refData.count / MemoryLayout<Float>.size
            #expect(refCount == validFrames * CohereNanoFrontend.nMels)
            var maxDiff: Float = 0
            var dot: Double = 0
            var normA: Double = 0
            var normB: Double = 0
            refData.withUnsafeBytes { raw in
                let refPtr = raw.bindMemory(to: Float.self)
                for i in 0..<refCount {
                    let a = mel[i]
                    let b = refPtr[i]
                    maxDiff = max(maxDiff, abs(a - b))
                    dot += Double(a) * Double(b)
                    normA += Double(a) * Double(a)
                    normB += Double(b) * Double(b)
                }
            }
            let cosine = dot / (sqrt(normA) * sqrt(normB))
            #expect(maxDiff < 5e-4)
            #expect(cosine > 0.999999)
        }

        // Verify live ANE transcription on real EN and ES test fixtures.
        let runtime = try CohereNanoRuntime(installed: installed)
        let enText = try runtime.transcribe(
            audioURL: enWav,
            languageTokenID: CohereNanoModelStore.tokenID(for: "en"),
            transcriptMode: .verbatim
        )
        let esText = try runtime.transcribe(
            audioURL: esWav,
            languageTokenID: CohereNanoModelStore.tokenID(for: "es"),
            transcriptMode: .verbatim
        )
        #expect(enText.contains("Congress began funding the Obscenity Initiative"))
        #expect(esText.contains("Agite ambos polvos secos juntos"))
    }
    #endif
}

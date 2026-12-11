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
}

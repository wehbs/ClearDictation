import Foundation

/// Files the app writes to its temporary folder for sharing or recording pronunciations.
/// They can't be deleted right after sharing, because the receiving app may still be copying them.
enum TemporaryExportFiles {
    static let historyFolder = "ClearDictationHistoryExport"
    static let templateFolder = "ClearDictationShare"
    static let pronunciationPrefix = "dict-pronunciation-"

    static func removeHistoryExports(in root: URL = FileManager.default.temporaryDirectory) {
        try? FileManager.default.removeItem(at: root.appendingPathComponent(historyFolder, isDirectory: true))
    }

    /// Clears everything left by an earlier run. Call only at launch, before anything can be in use.
    static func removeAll(in root: URL = FileManager.default.temporaryDirectory) {
        let fm = FileManager.default
        removeHistoryExports(in: root)
        try? fm.removeItem(at: root.appendingPathComponent(templateFolder, isDirectory: true))
        for name in (try? fm.contentsOfDirectory(atPath: root.path)) ?? []
        where name.hasPrefix(pronunciationPrefix) && name.hasSuffix(".wav") {
            try? fm.removeItem(at: root.appendingPathComponent(name, isDirectory: false))
        }
    }
}

import Foundation

public enum ClearDictTemplateError: LocalizedError, Equatable, Sendable {
    case fileTooLarge
    case unreadableFile
    case invalidFormat
    case unsupportedVersion(Int)
    case emptyTemplate

    public var errorDescription: String? {
        switch self {
        case .fileTooLarge:
            "This template file is too large to import."
        case .unreadableFile:
            "Couldn't read the selected template file."
        case .invalidFormat:
            "This file isn't a valid Clear Dictation template."
        case .unsupportedVersion(let version):
            "This template (v\(version)) requires a newer version of Clear Dictation."
        case .emptyTemplate:
            "This template doesn't contain any dictionary terms or voice snippets."
        }
    }
}

/// Portable, human-readable `.cleardict` JSON template for sharing custom dictionaries
/// or voice snippet packs between Clear Dictation users without any server or account.
public struct ClearDictTemplate: Codable, Equatable, Identifiable, Sendable {
    public enum Kind: String, Codable, Equatable, Sendable {
        case dictionary
        case snippets
    }

    public struct SnippetEntry: Codable, Equatable, Sendable, Identifiable {
        public var id: String { ClearDictTemplate.normalizedKey(trigger) }
        public var trigger: String
        public var expansion: String

        public init(trigger: String, expansion: String) {
            self.trigger = trigger
            self.expansion = expansion
        }
    }

    public struct MergeSummary: Equatable, Sendable {
        public let addedCount: Int
        public let updatedCount: Int
        public let unchangedCount: Int

        public init(addedCount: Int, updatedCount: Int, unchangedCount: Int) {
            self.addedCount = addedCount
            self.updatedCount = updatedCount
            self.unchangedCount = unchangedCount
        }

        public var totalChanges: Int {
            addedCount + updatedCount
        }
    }

    public static let currentFormatVersion = 1
    public static let fileExtension = "cleardict"
    public static let utTypeIdentifier = "wehbellc.ClearDictation.dictionary-template"
    public static let maxImportBytes = 2 * 1024 * 1024

    public let id: UUID
    public var formatVersion: Int
    public var kind: Kind
    public var name: String
    public var linkedStyles: [DictationStyle]
    public var entries: [String: String]
    public var snippets: [SnippetEntry]

    private init(
        validatedID: UUID,
        formatVersion: Int,
        kind: Kind,
        name: String,
        linkedStyles: [DictationStyle],
        sanitizedEntries: [String: String],
        sanitizedSnippets: [SnippetEntry]
    ) {
        self.id = validatedID
        self.formatVersion = formatVersion
        self.kind = kind
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        self.name = trimmedName.isEmpty
            ? (kind == .snippets ? "Voice Snippets" : "Shared Dictionary")
            : trimmedName
        self.linkedStyles = CustomDictionary.normalizedStyles(linkedStyles)
        self.entries = sanitizedEntries
        self.snippets = sanitizedSnippets
    }

    public init(
        id: UUID = UUID(),
        formatVersion: Int = currentFormatVersion,
        kind: Kind,
        name: String,
        linkedStyles: [DictationStyle] = [],
        entries: [String: String] = [:],
        snippets: [SnippetEntry] = []
    ) {
        self.init(
            validatedID: id,
            formatVersion: formatVersion,
            kind: kind,
            name: name,
            linkedStyles: linkedStyles,
            sanitizedEntries: Self.sanitizeEntries(entries),
            sanitizedSnippets: Self.sanitizeSnippets(snippets)
        )
    }

    public static func dictionary(
        name: String,
        linkedStyles: [DictationStyle] = [],
        entries: [String: String]
    ) -> ClearDictTemplate {
        ClearDictTemplate(
            kind: .dictionary,
            name: name,
            linkedStyles: linkedStyles,
            entries: entries,
            snippets: []
        )
    }

    public static func fromCustomDictionary(_ dictionary: CustomDictionary) -> ClearDictTemplate {
        ClearDictTemplate.dictionary(
            name: dictionary.name,
            linkedStyles: dictionary.linkedStyles,
            entries: dictionary.entries
        )
    }

    public static func snippetsPack(
        name: String = "Voice Snippets",
        snippets: [DictationSnippet]
    ) -> ClearDictTemplate {
        ClearDictTemplate(
            kind: .snippets,
            name: name,
            linkedStyles: [],
            entries: [:],
            snippets: snippets.map { SnippetEntry(trigger: $0.trigger, expansion: $0.expansion) }
        )
    }

    public var itemCount: Int {
        switch kind {
        case .dictionary: entries.count
        case .snippets: snippets.count
        }
    }

    public var sortedEntries: [(term: String, rule: String)] {
        entries
            .map { (term: $0.key, rule: $0.value) }
            .sorted { $0.term.localizedCaseInsensitiveCompare($1.term) == .orderedAscending }
    }

    public var sortedSnippets: [SnippetEntry] {
        snippets.sorted {
            $0.trigger.localizedCaseInsensitiveCompare($1.trigger) == .orderedAscending
        }
    }

    public var suggestedFileName: String {
        let precomposed = name.precomposedStringWithCanonicalMapping
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: " -_"))
        let cleanedScalars = precomposed.unicodeScalars.map { allowed.contains($0) ? Character($0) : " " }
        let collapsed = String(cleanedScalars)
            .split(whereSeparator: { $0.isWhitespace })
            .joined(separator: "-")
            .trimmingCharacters(in: CharacterSet(charactersIn: "-_"))
        let stem = collapsed.isEmpty ? "ClearDictation-Template" : String(collapsed.prefix(48))
        return "\(stem).\(Self.fileExtension)"
    }

    // MARK: - Codable

    private enum CodingKeys: String, CodingKey {
        case formatVersion
        case kind
        case name
        case linkedStyles
        case entries
        case snippets
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let version = try container.decodeIfPresent(Int.self, forKey: .formatVersion) ?? Self.currentFormatVersion
        guard version >= 1 else {
            throw ClearDictTemplateError.invalidFormat
        }
        guard version <= Self.currentFormatVersion else {
            throw ClearDictTemplateError.unsupportedVersion(version)
        }

        let rawEntries = try container.decodeIfPresent([String: String].self, forKey: .entries) ?? [:]
        let rawSnippets = try container.decodeIfPresent([SnippetEntry].self, forKey: .snippets) ?? []
        let cleanEntries = Self.sanitizeEntries(rawEntries)
        let cleanSnippets = Self.sanitizeSnippets(rawSnippets)

        let decodedKind: Kind
        if let explicitKind = try container.decodeIfPresent(Kind.self, forKey: .kind) {
            decodedKind = explicitKind
        } else if !cleanEntries.isEmpty {
            decodedKind = .dictionary
        } else if !cleanSnippets.isEmpty {
            decodedKind = .snippets
        } else {
            throw ClearDictTemplateError.emptyTemplate
        }

        let rawStyleStrings = (try? container.decodeIfPresent([String].self, forKey: .linkedStyles)) ?? []
        let decodedStyles = rawStyleStrings.compactMap { DictationStyle(rawValue: $0) }
        let decodedName = try container.decodeIfPresent(String.self, forKey: .name) ?? ""

        self.init(
            validatedID: UUID(),
            formatVersion: version,
            kind: decodedKind,
            name: decodedName,
            linkedStyles: decodedStyles,
            sanitizedEntries: decodedKind == .dictionary ? cleanEntries : [:],
            sanitizedSnippets: decodedKind == .snippets ? cleanSnippets : []
        )

        if self.itemCount == 0 {
            throw ClearDictTemplateError.emptyTemplate
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(formatVersion, forKey: .formatVersion)
        try container.encode(kind, forKey: .kind)
        try container.encode(name, forKey: .name)
        switch kind {
        case .dictionary:
            if !linkedStyles.isEmpty {
                try container.encode(linkedStyles, forKey: .linkedStyles)
            }
            try container.encode(entries, forKey: .entries)
        case .snippets:
            try container.encode(sortedSnippets, forKey: .snippets)
        }
    }

    // MARK: - Serialization

    public func encodeJSON() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(self)
    }

    public static func decode(from data: Data) throws -> ClearDictTemplate {
        guard data.count <= maxImportBytes else {
            throw ClearDictTemplateError.fileTooLarge
        }
        let decoder = JSONDecoder()
        do {
            return try decoder.decode(ClearDictTemplate.self, from: data)
        } catch let error as ClearDictTemplateError {
            throw error
        } catch {
            throw ClearDictTemplateError.invalidFormat
        }
    }

    public static func decode(fromFileURL url: URL) throws -> ClearDictTemplate {
        let accessed = url.startAccessingSecurityScopedResource()
        defer {
            if accessed {
                url.stopAccessingSecurityScopedResource()
            }
        }
        // Read at most `maxImportBytes + 1` bytes via FileHandle so symlinks or unmaterialized
        // File Provider URLs cannot trigger an unbounded RAM spike before size validation.
        let data: Data
        do {
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            data = try handle.read(upToCount: maxImportBytes + 1) ?? Data()
        } catch {
            throw ClearDictTemplateError.unreadableFile
        }
        if data.count > maxImportBytes {
            throw ClearDictTemplateError.fileTooLarge
        }
        return try decode(from: data)
    }

    // MARK: - Merge Preview & Application

    /// Summarizes how merging this template's vocabulary entries into `existing` would behave.
    public func vocabularyMergeSummary(
        into existing: [String: String],
        overwriteExisting: Bool = false
    ) -> MergeSummary {
        var existingByKey: [String: [(key: String, value: String)]] = [:]
        existingByKey.reserveCapacity(existing.count)
        for key in existing.keys.sorted() {
            let norm = Self.normalizedKey(key)
            existingByKey[norm, default: []].append((key, existing[key] ?? ""))
        }

        var added = 0
        var updated = 0
        var unchanged = 0
        for (term, rule) in sortedEntries {
            let norm = Self.normalizedKey(term)
            if let matches = existingByKey[norm], !matches.isEmpty {
                let alreadyExactSingle = matches.count == 1
                    && matches[0].key == term
                    && matches[0].value == rule
                if overwriteExisting && !alreadyExactSingle {
                    updated += 1
                } else {
                    unchanged += 1
                }
            } else {
                added += 1
            }
        }
        return MergeSummary(addedCount: added, updatedCount: updated, unchangedCount: unchanged)
    }

    /// Counts how many incoming vocabulary terms already exist in `existing` with a different spelling or rule.
    public func vocabularyConflictCount(against existing: [String: String]) -> Int {
        vocabularyMergeSummary(into: existing, overwriteExisting: true).updatedCount
    }

    /// Merges this template's vocabulary entries into `existing`, deduplicating case-insensitively.
    public func mergedVocabulary(
        into existing: [String: String],
        overwriteExisting: Bool = false
    ) -> [String: String] {
        var result = existing
        var existingKeysByNorm: [String: [String]] = [:]
        existingKeysByNorm.reserveCapacity(existing.count)
        for key in existing.keys.sorted() {
            existingKeysByNorm[Self.normalizedKey(key), default: []].append(key)
        }

        for (term, rule) in sortedEntries {
            let norm = Self.normalizedKey(term)
            if let matchedKeys = existingKeysByNorm[norm], !matchedKeys.isEmpty {
                guard overwriteExisting else { continue }
                for matchedKey in matchedKeys where matchedKey != term {
                    result.removeValue(forKey: matchedKey)
                }
                result[term] = rule
                existingKeysByNorm[norm] = [term]
            } else {
                result[term] = rule
                existingKeysByNorm[norm] = [term]
            }
        }
        return result
    }

    /// Summarizes how merging this template's voice snippets into `existing` would behave.
    public func snippetsMergeSummary(
        into existing: [DictationSnippet],
        overwriteExisting: Bool = false
    ) -> MergeSummary {
        var existingByKey: [String: [DictationSnippet]] = [:]
        existingByKey.reserveCapacity(existing.count)
        for item in existing {
            existingByKey[Self.normalizedKey(item.trigger), default: []].append(item)
        }

        var added = 0
        var updated = 0
        var unchanged = 0
        for incoming in sortedSnippets {
            let norm = Self.normalizedKey(incoming.trigger)
            if let matches = existingByKey[norm], !matches.isEmpty {
                let alreadyExactSingle = matches.count == 1
                    && matches[0].trigger == incoming.trigger
                    && matches[0].expansion == incoming.expansion
                if overwriteExisting && !alreadyExactSingle {
                    updated += 1
                } else {
                    unchanged += 1
                }
            } else {
                added += 1
            }
        }
        return MergeSummary(addedCount: added, updatedCount: updated, unchangedCount: unchanged)
    }

    /// Counts how many incoming snippets overlap with existing triggers that have different text.
    public func snippetsConflictCount(against existing: [DictationSnippet]) -> Int {
        snippetsMergeSummary(into: existing, overwriteExisting: true).updatedCount
    }

    /// Merges this template's voice snippets into `existing`, deduplicating triggers case-insensitively.
    public func mergedSnippets(
        into existing: [DictationSnippet],
        overwriteExisting: Bool = false
    ) -> [DictationSnippet] {
        var result = existing
        var firstIndexByKey: [String: Int] = [:]
        firstIndexByKey.reserveCapacity(existing.count)
        for (index, item) in result.enumerated() {
            let norm = Self.normalizedKey(item.trigger)
            if firstIndexByKey[norm] == nil {
                firstIndexByKey[norm] = index
            }
        }

        var duplicateIndicesToRemove = Set<Int>()
        for incoming in sortedSnippets {
            let norm = Self.normalizedKey(incoming.trigger)
            if let idx = firstIndexByKey[norm] {
                guard overwriteExisting else { continue }
                result[idx].trigger = incoming.trigger
                result[idx].expansion = incoming.expansion
                // Mark any extra case-colliding existing duplicates for removal.
                for otherIdx in (idx + 1)..<result.count where Self.normalizedKey(result[otherIdx].trigger) == norm {
                    duplicateIndicesToRemove.insert(otherIdx)
                }
            } else {
                firstIndexByKey[norm] = result.count
                result.append(DictationSnippet(trigger: incoming.trigger, expansion: incoming.expansion))
            }
        }
        if !duplicateIndicesToRemove.isEmpty {
            result = result.enumerated().compactMap { idx, item in
                duplicateIndicesToRemove.contains(idx) ? nil : item
            }
        }
        return result
    }

    // MARK: - Sanitization

    static func normalizedKey(_ text: String) -> String {
        text.trimmingCharacters(in: .whitespacesAndNewlines)
            .precomposedStringWithCanonicalMapping
            .lowercased()
    }

    private static func sanitizeEntries(_ raw: [String: String]) -> [String: String] {
        var result: [String: String] = [:]
        result.reserveCapacity(raw.count)
        var keysByNorm: [String: String] = [:]
        for key in raw.keys.sorted() {
            let cleanKey = key.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleanKey.isEmpty else { continue }
            let cleanValue = (raw[key] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let norm = normalizedKey(cleanKey)
            if let prior = keysByNorm[norm] {
                let priorValue = result[prior] ?? ""
                // Prefer preserving an entry with a non-empty rule when keys differ only by case.
                if !priorValue.isEmpty && cleanValue.isEmpty {
                    continue
                }
                if prior != cleanKey {
                    result.removeValue(forKey: prior)
                }
            }
            result[cleanKey] = cleanValue
            keysByNorm[norm] = cleanKey
        }
        return result
    }

    private static func sanitizeSnippets(_ raw: [SnippetEntry]) -> [SnippetEntry] {
        var result: [SnippetEntry] = []
        result.reserveCapacity(raw.count)
        var indexByNorm: [String: Int] = [:]
        indexByNorm.reserveCapacity(raw.count)
        for entry in raw {
            let trigger = entry.trigger.trimmingCharacters(in: .whitespacesAndNewlines)
            let expansion = entry.expansion.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trigger.isEmpty, !expansion.isEmpty else { continue }
            let norm = normalizedKey(trigger)
            if let idx = indexByNorm[norm] {
                result[idx] = SnippetEntry(trigger: trigger, expansion: expansion)
            } else {
                indexByNorm[norm] = result.count
                result.append(SnippetEntry(trigger: trigger, expansion: expansion))
            }
        }
        return result
    }
}

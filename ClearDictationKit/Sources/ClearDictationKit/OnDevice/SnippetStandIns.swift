import Foundation

/// Inserts voice snippets in code instead of asking the cleanup model to do it.
///
/// Each spoken trigger becomes a short link-shaped stand-in (`snip1.app`) before cleanup, and the
/// stand-in becomes the saved text afterwards. The model never sees saved snippets, so it can't pick
/// the wrong one or reword it. Models copy links unchanged and keep the words around them, which
/// isn't true of the trigger phrase itself ("support email" can come back as "support@email.com").
struct SnippetStandIns: Sendable {
    /// The transcript with every spoken trigger replaced by its stand-in.
    let transcript: String
    private let prefix: String
    /// Saved text for stand-in 1, 2, 3…
    private let expansions: [String]
    private let isVeryCasual: Bool
    /// Dictionary terms, which are never mistaken for a garbled stand-in.
    private let vocabularyLower: Set<String>

    private static let prefixes = ["snip", "clip", "slot", "item"]
    private static let lastResortPrefix = "snippetlink"

    var isEmpty: Bool { expansions.isEmpty }

    init(transcript: String, snippets: [String: String], style: DictationStyle, vocabulary: [String: String] = [:]) {
        isVeryCasual = style == .veryCasual
        vocabularyLower = Set(vocabulary.keys.map { $0.lowercased() })
        // Never reuse a name the speaker actually said.
        prefix = Self.prefixes.first {
            transcript.range(of: $0 + #"\s?[0-9]"#, options: [.regularExpression, .caseInsensitive]) == nil
        } ?? Self.lastResortPrefix

        // Longest trigger first, so "work email address" wins over "work email".
        let ordered = snippets.sorted {
            $0.key.count != $1.key.count ? $0.key.count > $1.key.count : $0.key < $1.key
        }
        var taken = ordered.isEmpty ? [] : LocalCleanupSpanRetriever.protectedEmailAndURLRanges(in: transcript)
        var spoken: [(range: NSRange, expansion: String)] = []
        for (trigger, expansion) in ordered {
            for range in LocalCleanupPromptBuilder.matchingSnippetRanges(trigger: trigger, in: transcript)
            where !taken.contains(where: { NSIntersectionRange($0, range).length > 0 }) {
                taken.append(range)
                spoken.append((range, expansion))
            }
        }
        spoken.sort { $0.range.location < $1.range.location }

        // A repeated trigger keeps one stand-in, so stutters still collapse.
        var expansions: [String] = []
        let replaced = NSMutableString(string: transcript)
        let numbers = spoken.map { item -> Int in
            if let known = expansions.firstIndex(of: item.expansion) { return known + 1 }
            expansions.append(item.expansion)
            return expansions.count
        }
        for (item, number) in zip(spoken, numbers).reversed() {
            replaced.replaceCharacters(in: item.range, with: "\(prefix)\(number).app")
        }
        self.transcript = replaced as String
        self.expansions = expansions
    }

    /// Ranges of stand-ins in a prepared transcript, so dictionary matching can skip them.
    static func ranges(in transcript: String) -> [NSRange] {
        let names = (prefixes + [lastResortPrefix]).joined(separator: "|")
        guard transcript.contains(".app"),
              let regex = try? NSRegularExpression(pattern: #"\b(?:"# + names + #")[0-9]{1,3}\.app\b"#) else { return [] }
        return regex.matches(in: transcript, range: NSRange(transcript.startIndex..., in: transcript)).map(\.range)
    }

    /// Replaces every stand-in in cleaned text with its saved text. If the model garbled one
    /// beyond recognition, returns the speaker's own words with the saved text filled in.
    func restoreFinal(_ cleaned: String) -> String {
        guard !isEmpty else { return cleaned }
        let present = Set(matches(in: cleaned).map(\.index))
        let missing = expansions.indices.filter { !present.contains($0) }
        // Nothing missing, or the speaker took a snippet back and no odd link was left behind.
        let garbled = missing.isEmpty ? [] : unknownLinks(in: cleaned)
        guard !garbled.isEmpty else { return restore(cleaned) }
        guard garbled.count == missing.count else {
            return restore(transcript)
        }
        let repaired = NSMutableString(string: cleaned)
        for (range, index) in zip(garbled, missing).reversed() {
            repaired.replaceCharacters(in: range, with: "\(prefix)\(index + 1).app")
        }
        return restore(repaired as String)
    }

    /// `.app` links in the output that nobody said and no dictionary contains, such as "snipe.app".
    private func unknownLinks(in cleaned: String) -> [NSRange] {
        guard transcript.range(of: #"\bdot app\b"#, options: [.regularExpression, .caseInsensitive]) == nil,
              let regex = try? NSRegularExpression(
                  pattern: #"(?<![\p{L}\p{N}./@-])(?:https?://)?[\p{L}\p{N}-]+\.app(?![\p{L}\p{N}/])"#,
                  options: [.caseInsensitive]
              ) else { return [] }
        let known = Set(matches(in: cleaned).map(\.range.location))
        let source = cleaned as NSString
        return regex.matches(in: cleaned, range: NSRange(location: 0, length: source.length)).map(\.range).filter {
            let link = source.substring(with: $0).lowercased()
            return !known.contains($0.location) && !vocabularyLower.contains(link)
                && transcript.range(of: link, options: .caseInsensitive) == nil
        }
    }

    private func matches(in text: String) -> [(range: NSRange, index: Int)] {
        guard !isEmpty,
              let regex = try? NSRegularExpression(
                  pattern: #"(?<![\p{L}\p{N}])(?:https?://)?"# + prefix + #"[\s-]?([0-9]{1,3})\s?\.\s?app(?![\p{L}\p{N}])/?"#,
                  options: [.caseInsensitive]
              ) else { return [] }
        let source = text as NSString
        return regex.matches(in: text, range: NSRange(location: 0, length: source.length)).compactMap { match in
            guard let number = Int(source.substring(with: match.range(at: 1))),
                  expansions.indices.contains(number - 1) else { return nil }
            return (match.range, number - 1)
        }
    }

    /// Replaces every recognizable stand-in with its saved text.
    func restore(_ text: String) -> String {
        guard !isEmpty else { return text }
        let source = text as NSString
        let result = NSMutableString(string: text)
        for match in matches(in: text).reversed() {
            let expansion = styled(expansions[match.index])
            var range = match.range
            // Saved text that already ends a sentence doesn't need a second period.
            let end = range.location + range.length
            if let last = expansion.last, ".!?".contains(last),
               end < source.length, source.substring(with: NSRange(location: end, length: 1)) == "." {
                range.length += 1
            }
            result.replaceCharacters(in: range, with: expansion)
        }
        let restored = result as String
        return isVeryCasual ? ClearDictationConstants.stripCasualTrailingPeriod(restored) : restored
    }

    /// Same as `restore`, but hides a stand-in that is still being written at the end of a streamed partial.
    func restorePartial(_ text: String) -> String {
        guard !isEmpty else { return text }
        let tail = text.suffix(while: { $0.isLetter || $0.isNumber || $0 == "." })
        let isUnfinished = !tail.isEmpty && expansions.indices.contains {
            let standIn = "\(prefix)\($0 + 1).app"
            return tail.count < standIn.count && standIn.hasPrefix(tail.lowercased())
        }
        return restore(isUnfinished ? String(text.dropLast(tail.count)) : text)
    }

    /// Very casual text is all lowercase, except links, whose capitals can matter.
    private func styled(_ expansion: String) -> String {
        guard isVeryCasual else { return expansion }
        return ClearDictationConstants.restoreSnippetURLCase(
            in: expansion.lowercased(), snippets: ["snippet": expansion], rawTranscript: "snippet"
        )
    }
}

private extension String {
    func suffix(while predicate: (Character) -> Bool) -> Substring {
        var start = endIndex
        while start > startIndex, predicate(self[index(before: start)]) { start = index(before: start) }
        return self[start...]
    }
}

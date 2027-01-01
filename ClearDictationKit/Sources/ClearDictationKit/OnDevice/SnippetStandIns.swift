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
    /// Saved text and the speaker's own words for stand-in 1, 2, 3…
    private let entries: [(expansion: String, spoken: String)]
    private let isVeryCasual: Bool
    /// Dictionary terms, which are never mistaken for a garbled stand-in.
    private let vocabularyLower: Set<String>

    private static let prefixes = ["snip", "clip", "slot", "item"]
    private static let lastResortPrefix = "snippetlink"

    var isEmpty: Bool { entries.isEmpty }

    init(transcript: String, snippets: [String: String], style: DictationStyle, vocabulary: [String: String] = [:]) {
        isVeryCasual = style == .veryCasual
        vocabularyLower = Set(vocabulary.keys.map { $0.lowercased() })
        // Never reuse a word the speaker actually said, however it was spelled ("snip-1.app", "snip one").
        prefix = Self.prefixes.first {
            transcript.range(of: #"(?<![\p{L}\p{N}])"# + $0 + #"(?!\p{L})"#, options: [.regularExpression, .caseInsensitive]) == nil
        } ?? Self.lastResortPrefix

        // Longest trigger first, so "work email address" wins over "work email".
        let ordered = snippets.sorted {
            $0.key.count != $1.key.count ? $0.key.count > $1.key.count : $0.key < $1.key
        }
        let found = ordered.compactMap { trigger, expansion -> (trigger: String, expansion: String, ranges: [NSRange])? in
            let ranges = LocalCleanupPromptBuilder.matchingSnippetRanges(trigger: trigger, in: transcript)
            return ranges.isEmpty ? nil : (trigger, expansion, ranges)
        }
        var taken: [NSRange] = []
        var addresses: [SpokenAddress] = []
        if !found.isEmpty {
            taken = LocalCleanupSpanRetriever.protectedEmailAndURLRanges(in: transcript)
                + Self.dictionaryRanges(vocabulary: vocabulary, triggers: found.map(\.trigger), in: transcript)
            addresses = Self.spokenAddresses(in: transcript)
        }
        let source = transcript as NSString
        var spoken: [(range: NSRange, expansion: String)] = []
        for item in found {
            for range in item.ranges
            where !taken.contains(where: { NSIntersectionRange($0, range).length > 0 })
                && !addresses.contains(where: { $0.contains(range) }) {
                taken.append(range)
                spoken.append((range, item.expansion))
            }
        }
        spoken.sort { $0.range.location < $1.range.location }

        // A repeated trigger keeps one stand-in, so stutters still collapse.
        var entries: [(expansion: String, spoken: String)] = []
        let replaced = NSMutableString(string: transcript)
        let numbers = spoken.map { item -> Int in
            if let known = entries.firstIndex(where: { $0.expansion == item.expansion }) { return known + 1 }
            entries.append((item.expansion, source.substring(with: item.range)))
            return entries.count
        }
        for (item, number) in zip(spoken, numbers).reversed() {
            replaced.replaceCharacters(in: item.range, with: "\(prefix)\(number).app")
        }
        self.transcript = replaced as String
        self.entries = entries
    }

    // MARK: - Words that are not snippets

    /// Dictionary terms that contain a trigger, such as `Press Ganey` for "press", or that spell it
    /// differently, such as `GreenRoom` for "green room". The dictionary wins there.
    private static func dictionaryRanges(vocabulary: [String: String], triggers: [String], in transcript: String) -> [NSRange] {
        func key(_ text: String) -> String {
            LocalCleanupPromptBuilder.foldASCII(text).filter { $0.isLetter || $0.isNumber }
        }
        let triggerKeys = triggers.map { (key: key($0), lower: $0.lowercased()) }
        return vocabulary.keys.filter { term in
            let termKey = key(term)
            return triggerKeys.contains { trigger in
                termKey.contains(trigger.key) && term.lowercased() != trigger.lower
            }
        }.flatMap { LocalCleanupPromptBuilder.matchingSnippetRanges(trigger: $0, in: transcript) }
    }

    /// An email address or web address said out loud: "press at northbank dot org slash press".
    private struct SpokenAddress {
        let whole: NSRange
        let host: NSRange

        /// A trigger that only ends at the "at" ("my home address at acme.com") is not part of the address.
        func contains(_ range: NSRange) -> Bool {
            NSIntersectionRange(host, range).length > 0 || NSIntersectionRange(whole, range).length == range.length
        }
    }

    private static let spokenAddressRegex: NSRegularExpression = {
        let word = #"[\p{L}\p{N}_-]+"#
        let local = word + #"(?:(?:\s+(?:dot|underscore|dash|hyphen)\s+|\.)"# + word + #")*\s+at\s+"#
        let host = word + #"(?:(?:\s+dot\s+|\.)"# + word + #")*(?:\s+dot\s+|\.)\p{L}{2,}"#
        let path = #"(?:(?:\s+(?:forward\s+)?slash\s+|/)"# + word + ")*"
        return try! NSRegularExpression(
            pattern: #"(?<![\p{L}\p{N}])(?:"# + local + ")?(" + host + path + #")(?![\p{L}\p{N}])"#,
            options: [.caseInsensitive]
        )
    }()

    private static func spokenAddresses(in transcript: String) -> [SpokenAddress] {
        spokenAddressRegex.matches(in: transcript, range: NSRange(transcript.startIndex..., in: transcript))
            .map { SpokenAddress(whole: $0.range, host: $0.range(at: 1)) }
    }

    /// Ranges of stand-ins in a prepared transcript, so dictionary matching can skip them.
    static func ranges(in transcript: String) -> [NSRange] {
        let names = (prefixes + [lastResortPrefix]).joined(separator: "|")
        guard transcript.contains(".app"),
              let regex = try? NSRegularExpression(pattern: #"\b(?:"# + names + #")[0-9]{1,3}\.app\b"#) else { return [] }
        return regex.matches(in: transcript, range: NSRange(transcript.startIndex..., in: transcript)).map(\.range)
    }

    // MARK: - Putting saved text back

    /// Replaces every stand-in in the finished text. If the model garbled one, returns the speaker's
    /// own words with the saved text filled in, because only the transcript says where it belongs.
    func restoreFinal(_ cleaned: String) -> String {
        guard !isEmpty else { return cleaned }
        let present = Set(matches(in: cleaned).map(\.index))
        let isGarbled = present.count < entries.count && hasUnknownLink(cleaned)
        guard isGarbled else { return restore(cleaned) }
        return restore(isVeryCasual ? ClearDictationConstants.applyVeryCasualStyle(transcript) : transcript)
    }

    /// Whether the output has an `.app` link that nobody said and no dictionary contains, such as "snipe.app".
    private func hasUnknownLink(_ cleaned: String) -> Bool {
        guard let regex = try? NSRegularExpression(
            pattern: #"(?<![\p{L}\p{N}./@-])(?:https?://)?([\p{L}\p{N}-]+)\.app(?![\p{L}\p{N}/])"#,
            options: [.caseInsensitive]
        ) else { return false }
        func letters(_ text: String) -> String { text.lowercased().filter { $0.isLetter || $0.isNumber } }
        let known = Set(matches(in: cleaned).map(\.range.location))
        let source = cleaned as NSString
        let said = letters(transcript)
        return regex.matches(in: cleaned, range: NSRange(location: 0, length: source.length)).contains {
            let name = source.substring(with: $0.range(at: 1)).lowercased()
            return !known.contains($0.range.location) && !vocabularyLower.contains(name + ".app")
                && !said.contains(letters(name) + "app") && !said.contains(letters(name) + "dotapp")
        }
    }

    private func matches(in text: String) -> [(range: NSRange, index: Int)] {
        guard !isEmpty,
              let regex = try? NSRegularExpression(
                  pattern: #"(?<![\p{L}\p{N}])(?:https?://)?"# + prefix
                      + #"[\s-]?([0-9]{1,3})\s?\.\s?app(?![\p{L}\p{N}])(?:/(?![\p{L}\p{N}]))?"#,
                  options: [.caseInsensitive]
              ) else { return [] }
        let source = text as NSString
        return regex.matches(in: text, range: NSRange(location: 0, length: source.length)).compactMap { match in
            guard let number = Int(source.substring(with: match.range(at: 1))),
                  entries.indices.contains(number - 1) else { return nil }
            return (match.range, number - 1)
        }
    }

    /// Replaces every recognizable stand-in with its saved text, or with the speaker's words
    /// when the text still says to take it back.
    func restore(_ text: String) -> String {
        guard !isEmpty else { return text }
        let source = text as NSString
        let result = NSMutableString(string: text)
        for match in matches(in: text).reversed() {
            var range = match.range
            let end = NSMaxRange(range)
            var saved: String
            if !Self.isWordSwap(entries[match.index].expansion), Self.isWithdrawn(after: source.substring(from: end)) {
                let spoken = entries[match.index].spoken
                saved = isVeryCasual ? spoken.lowercased() : spoken
            } else {
                saved = styled(entries[match.index].expansion)
                let next = end < source.length ? source.substring(with: NSRange(location: end, length: 1)) : ""
                if Self.replacesNext(next, after: saved) {
                    range.length += 1
                } else if ",;:?!".contains(next), !next.isEmpty, Self.endsSentence(saved) {
                    saved.removeLast()
                }
            }
            // "Alex at snip1.app" can come back as "alex@snip1.app".
            if range.location > 0, source.substring(with: NSRange(location: range.location - 1, length: 1)) == "@" {
                range = NSRange(location: range.location - 1, length: range.length + 1)
                saved = " at " + saved
            }
            result.replaceCharacters(in: range, with: saved)
        }
        let restored = result as String
        return isVeryCasual ? ClearDictationConstants.stripCasualTrailingPeriod(restored) : restored
    }

    /// Saved text that already ends a sentence doesn't need another mark, nor a link ending in "/" another slash.
    private static func replacesNext(_ next: String, after saved: String) -> Bool {
        guard let last = saved.last else { return false }
        switch next {
        case ".": return ".!?".contains(last)
        case ",", ";", ":": return "!?".contains(last)
        case "/": return last == "/"
        default: return false
        }
    }

    private static let abbreviations: Set<String> = [
        "inc", "ltd", "corp", "co", "llc", "st", "ave", "rd", "ln", "blvd", "dr", "apt", "ste",
        "jr", "sr", "mr", "mrs", "ms", "prof", "etc", "no", "vs",
    ]

    /// Whether the last period ends a sentence, unlike the ones in "Acme Inc." and "9 a.m."
    private static func endsSentence(_ saved: String) -> Bool {
        guard saved.hasSuffix("."), let word = saved.split(whereSeparator: \.isWhitespace).last?.dropLast() else { return false }
        return !word.isEmpty && !word.contains(".") && !abbreviations.contains(word.lowercased())
    }

    private static let withdrawalRegex: NSRegularExpression = {
        let that = #"(?:that|it|this)"#
        let cue = #"(?:(?:scratch|strike|delete|erase|cancel|forget|disregard|ignore|remove)\s+"# + that
            + #"|(?:leave|take)\s+"# + that + #"\s+out|never\s?mind|no,?\s+wait|wait,?\s+no|actually,?\s+no)\b"#
        let filler = #"(?:(?:actually|oh|um|uh|wait|no|sorry|well|okay|ok|and|please)[,\s]+)*"#
        // The rest of this sentence, or the start of the next one.
        return try! NSRegularExpression(
            pattern: #"^(?:(?![.!?](?:\s|$))[\s\S])*?(?:[.!?]\s+"# + filler + #"|(?<![\p{L}\p{N}]))"# + cue,
            options: [.caseInsensitive]
        )
    }()

    /// Whether the text right after a stand-in still says to drop it ("Scratch that, just call me.").
    private static func isWithdrawn(after rest: String) -> Bool {
        withdrawalRegex.firstMatch(in: rest, range: NSRange(rest.startIndex..., in: rest)) != nil
    }

    /// Live text up to the first stand-in whose saved text has to wait. The speaker may still take an
    /// address or link back, so those only appear once cleanup has finished, but word swaps show right
    /// away. The word still being written is held back too. Never ends in a space, because the keyboard
    /// trims what it inserts and would lose it.
    func restorePartial(_ text: String) -> String {
        guard !isEmpty else { return text }
        guard let lastSpace = text.lastIndex(where: \.isWhitespace) else { return "" }
        let live = NSMutableString(string: String(text[..<lastSpace]))
        for match in matches(in: live as String).reversed() where Self.isWordSwap(entries[match.index].expansion) {
            let start = match.range.location
            if start > 0, live.substring(with: NSRange(location: start - 1, length: 1)) == "@" { continue }
            live.replaceCharacters(in: match.range, with: styled(entries[match.index].expansion))
        }
        var settled = Substring(live as String)
        if let standIn = settled.range(
            of: #"(?<![\p{L}\p{N}])"# + prefix, options: [.regularExpression, .caseInsensitive]
        ) {
            settled = settled[..<standIn.lowerBound]
            settled = settled.lastIndex(where: \.isWhitespace).map { settled[..<$0] } ?? ""
        }
        return settled.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// A snippet that only respells a few everyday words ("okay" → "ok", "brb" → "be right back").
    /// There is nothing private in it to hold back or to take back ("Okay, never mind").
    private static func isWordSwap(_ expansion: String) -> Bool {
        expansion.range(
            of: #"^\p{L}[\p{Ll}'’]*(?: \p{L}[\p{Ll}'’]*){0,2}$"#, options: .regularExpression
        ) != nil
    }

    /// Very casual text is all lowercase, except links, whose capitals can matter.
    private func styled(_ expansion: String) -> String {
        guard isVeryCasual else { return expansion }
        return ClearDictationConstants.restoreSnippetURLCase(
            in: expansion.lowercased(), snippets: ["snippet": expansion], rawTranscript: "snippet"
        )
    }
}

import Foundation

/// Applies the `very casual` style (all lowercase, no final period) to what the speaker said, while
/// saved snippets stay exactly as they were saved: codes, passwords, addresses and names can depend on it.
///
/// For cleanup modes whose model writes snippets itself. Clear Local inserts them afterwards, through
/// `SnippetStandIns`.
struct VeryCasualStyler: Sendable {
    private struct Saved: Sendable {
        let text: String
        /// Matches the saved text without its final period, however the model cased or spaced it.
        let regex: NSRegularExpression
        /// Whether each mention in the transcript came from the trigger, in order. Only filled when the
        /// speaker also said the saved words themselves ("call us from the united states" for "US").
        let mentions: [Bool]
        let key: String
        var endsWithPeriod: Bool { text.hasSuffix(".") }
        var hasCapitals: Bool { text != text.lowercased() }
    }

    /// Longest first, so a longer snippet or link wins over a shorter one inside it.
    private let saved: [Saved]

    init(snippets: [String: String], rawTranscript: String) {
        var triggers: [String: [NSRange]] = [:]
        for (trigger, expansion) in snippets {
            let text = expansion.trimmingCharacters(in: .whitespacesAndNewlines)
            let ranges = LocalCleanupPromptBuilder.matchingSnippetRanges(trigger: trigger, in: rawTranscript)
            if !text.isEmpty, !ranges.isEmpty { triggers[text, default: []] += ranges }
        }
        var saved: [Saved] = []
        for (text, spoken) in triggers {
            guard let regex = Self.regex(for: text) else { continue }
            let literal = Self.matches(regex, in: rawTranscript).filter { range in
                !spoken.contains { NSIntersectionRange($0, range).length > 0 }
            }
            let mentions = literal.isEmpty ? [] : (spoken.map { ($0.location, true) } + literal.map { ($0.location, false) })
                .sorted { $0.0 < $1.0 }.map(\.1)
            saved.append(Saved(text: text, regex: regex, mentions: mentions, key: Self.key(text)))
            // A link keeps its capitals even when the model reworded the text around it.
            for link in Self.links(in: text) where link != text {
                guard let regex = Self.regex(for: link) else { continue }
                saved.append(Saved(text: link, regex: regex, mentions: [], key: Self.key(link)))
            }
        }
        self.saved = saved.sorted { ($0.text.count, $0.text) > ($1.text.count, $1.text) }
    }

    /// Styles finished text.
    func finish(_ text: String) -> String {
        let kept = keptRanges(in: text, isFinished: true)
        let styled = lowercasing(text, except: kept)
        guard let last = kept.last else { return ClearDictationConstants.stripCasualTrailingPeriod(styled) }
        let rest = (text as NSString).substring(from: NSMaxRange(last.range))
        // A saved final period stays. One the model added after the snippet goes.
        if rest.isEmpty { return styled }
        return rest == "." ? String(styled.dropLast()) : ClearDictationConstants.stripCasualTrailingPeriod(styled)
    }

    /// Styles live text. Stops where saved text may be starting, until it is clear how to write it,
    /// because text that is already in the field can't change without visibly rewriting it.
    func live(_ text: String) -> String {
        var settled = text
        if let start = pauseLocation(in: text) {
            settled = (text as NSString).substring(to: start)
        }
        // The keyboard trims what it types, so a space at the end would be lost.
        settled = settled.trimmingCharacters(in: .whitespacesAndNewlines)
        return lowercasing(settled, except: keptRanges(in: settled, isFinished: false))
    }

    private func pauseLocation(in text: String) -> Int? {
        var starts: [Int] = []
        for item in saved where item.hasCapitals {
            if !item.mentions.isEmpty, let first = Self.matches(item.regex, in: text).first {
                starts.append(first.location)
            }
            var index = text.index(text.endIndex, offsetBy: -(item.text.count + 8), limitedBy: text.startIndex) ?? text.startIndex
            while index < text.endIndex {
                let isBoundary = index == text.startIndex || !Self.isWord(text[text.index(before: index)]) || !Self.isWord(text[index])
                if isBoundary, !text[index].isWhitespace, item.key.hasPrefix(Self.key(String(text[index...]))) {
                    starts.append(NSRange(text.startIndex..<index, in: text).length)
                    break
                }
                index = text.index(after: index)
            }
        }
        return starts.min()
    }

    private func keptRanges(in text: String, isFinished: Bool) -> [(range: NSRange, text: String)] {
        let source = text as NSString
        var kept: [(range: NSRange, text: String)] = []
        for item in saved {
            var ranges = Self.matches(item.regex, in: text)
            if !item.mentions.isEmpty {
                let core = item.endsWithPeriod ? String(item.text.dropLast()) : item.text
                let exact = item.hasCapitals ? ranges.filter { source.substring(with: $0) == core } : []
                if exact.count == item.mentions.count(where: { $0 }) {
                    ranges = exact
                } else if ranges.count == item.mentions.count {
                    ranges = zip(ranges, item.mentions).filter(\.1).map(\.0)
                } else {
                    continue
                }
            }
            for range in ranges where !kept.contains(where: { NSIntersectionRange($0.range, range).length > 0 }) {
                guard item.endsWithPeriod else { kept.append((range, item.text)); continue }
                let end = NSMaxRange(range)
                if end < source.length, source.character(at: end) == 0x2E {
                    kept.append((NSRange(location: range.location, length: range.length + 1), item.text))
                } else if end == source.length, isFinished {
                    kept.append((range, item.text))
                } else {
                    kept.append((range, String(item.text.dropLast())))
                }
            }
        }
        return kept.sorted { $0.range.location < $1.range.location }
    }

    private func lowercasing(_ text: String, except kept: [(range: NSRange, text: String)]) -> String {
        let source = text as NSString
        var result = ""
        var start = 0
        for item in kept {
            result += source.substring(with: NSRange(location: start, length: item.range.location - start)).lowercased() + item.text
            start = NSMaxRange(item.range)
        }
        return result + source.substring(from: start).lowercased()
    }

    // MARK: - Matching

    private static func isWord(_ character: Character) -> Bool { character.isLetter || character.isNumber }

    private static func matches(_ regex: NSRegularExpression, in text: String) -> [NSRange] {
        regex.matches(in: text, range: NSRange(text.startIndex..., in: text)).map(\.range)
    }

    private static func regex(for text: String) -> NSRegularExpression? {
        let core = text.hasSuffix(".") ? String(text.dropLast()) : text
        guard let first = core.first, let last = core.last else { return nil }
        let words = core.split(whereSeparator: \.isWhitespace).map { word in
            NSRegularExpression.escapedPattern(for: String(word))
                .replacingOccurrences(of: "['‘’]", with: "['‘’]", options: .regularExpression)
                .replacingOccurrences(of: "[\"“”]", with: "[\"“”]", options: .regularExpression)
        }
        return try? NSRegularExpression(
            pattern: (isWord(first) ? #"(?<![\p{L}\p{N}])"# : "") + words.joined(separator: #"\s+"#)
                + (isWord(last) ? #"(?![\p{L}\p{N}])"# : ""),
            options: [.caseInsensitive]
        )
    }

    /// Lowercase text with plain quotes and single spaces, to compare text that is still arriving.
    private static func key(_ text: String) -> String {
        var key = ""
        for character in text.lowercased() {
            switch character {
            case "‘", "’": key.append("'")
            case "“", "”": key.append("\"")
            case _ where character.isWhitespace: if key.last != " " { key.append(" ") }
            default: key.append(character)
            }
        }
        return key
    }

    private static let linkRegex = try! NSRegularExpression(
        pattern: #"(?i)(?:https?://|www\.)\S+|[a-z0-9.-]+\.[a-z]{2,}/\S+|(?<![@\w.-])(?:[a-z0-9-]+\.)+[a-z]{2,}(?![@\w-])"#
    )

    private static func links(in text: String) -> [String] {
        matches(linkRegex, in: text).map { range in
            var link = (text as NSString).substring(with: range)
            while let last = link.last, ".,;:!?)]}>\"'\u{201D}\u{2019}".contains(last) { link.removeLast() }
            return link
        }.filter { $0 != $0.lowercased() }
    }
}

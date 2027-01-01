import Foundation

/// A last check on complete model output. Never rewrite the candidate or score ordinary edits.
enum TranscriptCleanupGuard {
    private static let preambles = [
        "here is the cleaned transcript", "here is your cleaned transcript",
        "here is the cleaned up transcript", "here is your cleaned up transcript",
        "here is the cleaned text", "here is your cleaned text",
        "here is the cleaned up text", "here is your cleaned up text",
        "here is the cleaned version", "here is the cleaned up version",
        "here is your cleaned version", "here is your cleaned up version",
        "here is the corrected transcript", "here is the revised transcript",
        "cleaned transcript", "cleaned up transcript", "corrected transcript",
        "sure here is", "certainly here is", "of course here is",
        "aquí está la transcripción corregida", "aquí tienes la transcripción corregida",
        "claro aquí tienes la transcripción"
    ]
    private static let replies = [
        "yes", "sure", "certainly", "of course", "absolutely", "here is",
        "i can help", "i d be happy to", "as an ai", "claro", "por supuesto"
    ]
    private static let suspiciousPrefixes = preambles + replies

    // Use the same spelling, punctuation and quote handling for prefixes and final output.
    private static func words(_ text: String) -> [String] {
        text.lowercased().replacingOccurrences(of: "here’s", with: "here is")
            .replacingOccurrences(of: "here's", with: "here is")
            .split { !$0.isLetter && !$0.isNumber }.map(String.init)
    }

    /// Providers send cumulative snapshots. Once a prefix is unambiguous, the next snapshot
    /// includes everything withheld. A possible assistant reply waits for final validation.
    static func shouldBuffer(_ snapshot: String) -> Bool {
        let prefix = words(String(snapshot.prefix(80))).joined(separator: " ")
        return suspiciousPrefixes.contains {
            $0.hasPrefix(prefix) || prefix.hasPrefix($0 + " ")
        }
    }

    static func rejects(rawTranscript: String, candidate: String, config: DictationConfig) -> Bool {
        let raw = rawTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleaned = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty, !cleaned.isEmpty, raw != cleaned else { return false }

        let output = discountExpansions(in: cleaned, raw: raw, config: config)
        let rawLength = raw.count
        let length = output.count
        if length >= 6 * rawLength && length - rawLength >= 300 { return true }

        let intro = words(String(output.prefix(80))).joined(separator: " ") + " "
        if let preamble = preambles.first(where: { intro.hasPrefix($0 + " ") }),
           !(" " + words(raw).joined(separator: " ") + " ").contains(" " + preamble + " ") {
            return true
        }

        // An acknowledgement alone is common dictation. Require substantial new content
        // and little overlap with the speaker's words before classifying it as an answer.
        if let reply = replies.first(where: { intro.hasPrefix($0 + " ") }),
           length >= 2 * rawLength, length >= rawLength + 40 {
            let spoken = words(raw)
            let generated = Set(words(output).filter { $0.count >= 4 })
            let original = Set(spoken)
            if !(spoken.joined(separator: " ") + " ").hasPrefix(reply + " "),
               generated.subtracting(original).count >= 6,
               generated.intersection(original).count * 4 < generated.count {
                return true
            }
        }

        guard length * 5 < rawLength, config.style != .conciseChat,
              !config.hasActiveCustomInstructions, !config.useBulletPoints,
              !output.contains("@") else { return false }
        let spoken = words(raw)
        if output.contains(where: \.isNumber),
           config.numbersAsDigits || config.resolvedLanguage != .english || raw.contains(where: \.isNumber) {
            return false
        }
        let correction = " " + spoken.joined(separator: " ") + " "
        if ["i mean", "make that", "start over", "correction", "sorry", "mejor", "digo",
            "quise decir", "perdón", "perdon", "borra", "olvida", "corrijo", "en realidad",
            "cancela", "espera", "en vez de", "elimina", "ignora", "rectifico"]
            .contains(where: { correction.contains(" " + $0 + " ") }) { return false }

        if LocalCleanupRuntime.isSuspiciousTruncation(
            candidate: output, rawTranscript: raw, style: config.style
        ) { return true }

        // For longer outputs require catastrophic word loss AND unrelated replacement text.
        guard spoken.count >= 24, !LocalCleanupRuntime.containsCancellationCue(in: raw) else { return false }
        let remaining = words(output)
        let content = Set(remaining.filter { $0.count >= 4 })
        return remaining.count * 5 < spoken.count && content.count >= 3 && content.isDisjoint(with: spoken)
    }

    /// Count only expansions actually present, once per spoken whole-token trigger. Mask them
    /// before checking the rest so a real snippet cannot excuse an unrelated runaway suffix.
    private static func discountExpansions(in candidate: String, raw: String, config: DictationConfig) -> String {
        guard !config.snippets.isEmpty else { return candidate }
        var replacements: [(range: Range<String.Index>, trigger: String)] = []
        for (trigger, expansion) in config.effectiveSnippets.sorted(by: { $0.value.count > $1.value.count }) {
            let styled = config.style == .veryCasual
                ? ClearDictationConstants.applyVeryCasualStyle(expansion) : expansion
            var occurrences = LocalCleanupPromptBuilder.boundaryAlignedOccurrences(
                of: styled, in: candidate, caseInsensitive: true
            )
            if occurrences.isEmpty, styled.hasSuffix(".") {
                // `SnippetStandIns` drops a final period before a comma or question mark.
                occurrences = LocalCleanupPromptBuilder.boundaryAlignedOccurrences(
                    of: String(styled.dropLast()), in: candidate, caseInsensitive: true
                )
            }
            guard !occurrences.isEmpty else { continue }
            var available = LocalCleanupPromptBuilder.matchingSnippetRanges(trigger: trigger, in: raw).count
            for occurrence in occurrences {
                guard available > 0 else { break }
                guard let range = Range(occurrence, in: candidate),
                      !replacements.contains(where: { $0.range.overlaps(range) }) else { continue }
                replacements.append((range, trigger))
                available -= 1
            }
        }
        guard !replacements.isEmpty else { return candidate }
        var output = ""
        var start = candidate.startIndex
        for (range, trigger) in replacements.sorted(by: { $0.range.lowerBound < $1.range.lowerBound }) {
            output += candidate[start..<range.lowerBound] + trigger
            start = range.upperBound
        }
        return output + candidate[start...]
    }
}

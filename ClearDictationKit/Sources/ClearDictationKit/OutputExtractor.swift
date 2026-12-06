import Foundation

public enum OutputExtractor {
    private static let openTag = "<output>"
    private static let closeTag = "</output>"

    /// Extracts the cleaned transcript from `<output>...</output>` tags.
    ///
    /// Splits on `<output>`, takes the last segment, strips everything from the first `</output>` onward
    /// (also supporting Anthropic responses that stop on `</output>` without emitting the closing tag),
    /// and trims surrounding whitespace. If `<output>` is absent, falls back cleanly to the trimmed raw string
    /// (removing any stray closing tag).
    public static func extract(from raw: String) -> String {
        if let lastOpenRange = raw.range(of: openTag, options: [.backwards, .caseInsensitive]) {
            let afterOpen = raw[lastOpenRange.upperBound...]
            let segment: Substring
            if let closeRange = afterOpen.range(of: closeTag, options: [.caseInsensitive]) {
                segment = afterOpen[..<closeRange.lowerBound]
            } else {
                segment = afterOpen
            }
            return segment.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        if let closeRange = raw.range(of: closeTag, options: [.caseInsensitive]) {
            return raw[..<closeRange.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
        }

        return raw.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

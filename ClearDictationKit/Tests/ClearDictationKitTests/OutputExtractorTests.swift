import CryptoKit
import Foundation
import Testing
@testable import ClearDictationKit

@Suite("OutputExtractor & Constants")
struct OutputExtractorTests {
    @Test("Extracts text from standard output tags with preceding thinking")
    func standardTagsWithPreamble() {
        let raw = """
        Let me apply the self-correction and remove filler words.
        <output>
        Tell the team standup is at 9:30am tomorrow.
        </output>
        """
        #expect(OutputExtractor.extract(from: raw) == "Tell the team standup is at 9:30am tomorrow.")
    }

    @Test("Takes the last output segment when multiple output tags appear")
    func multipleOutputTags() {
        let raw = """
        Draft: <output>Tell Sophie I'm leaving at 10am.</output>
        Wait, user corrected it to 10:30:
        <output>Tell Sophie I am leaving at 10:30am.</output>
        """
        #expect(OutputExtractor.extract(from: raw) == "Tell Sophie I am leaving at 10:30am.")
    }

    @Test("Handles Anthropic stop-sequence response without closing tag")
    func missingClosingTag() {
        let raw = "Applying rules...\n<output>\n  Schedule a meeting with Tom for Monday at 2pm.  "
        #expect(OutputExtractor.extract(from: raw) == "Schedule a meeting with Tom for Monday at 2pm.")
    }

    @Test("Preserves internal newlines while trimming outer whitespace")
    func multilineContent() {
        let raw = "<output>\n\nFirst paragraph.\n\nSecond paragraph.\n\n</output>"
        #expect(OutputExtractor.extract(from: raw) == "First paragraph.\n\nSecond paragraph.")
    }

    @Test("Returns empty string for empty output tags without leaking preamble")
    func emptyOutputTagDoesNotLeakPreamble() {
        let raw = "Internal draft notes.\n<output>   \n  </output>"
        #expect(OutputExtractor.extract(from: raw) == "")
    }

    @Test("Falls back cleanly when output tags are completely absent")
    func fallbackWithoutTags() {
        let raw = "  Tell Mike I'm actually really excited about the new project. \n"
        #expect(OutputExtractor.extract(from: raw) == "Tell Mike I'm actually really excited about the new project.")
    }

    @Test("Handles stray closing tag when opening tag is absent")
    func fallbackWithStrayClosingTag() {
        let raw = "  Order a large pepperoni pizza. </output> extra"
        #expect(OutputExtractor.extract(from: raw) == "Order a large pepperoni pizza.")
    }

    @Test("Matches output tags case-insensitively")
    func caseInsensitiveTags() {
        let raw = "Notes\n<OUTPUT>  Cleaned text here.  </OUTPUT>"
        #expect(OutputExtractor.extract(from: raw) == "Cleaned text here.")
    }

    @Test("defaultSystemPrompt matches dictation-eval system_prompt.txt verbatim")
    func defaultSystemPromptMatchesVerbatim() {
        let data = Data(ClearDictationConstants.defaultSystemPrompt.utf8)
        let digest = SHA256.hash(data: data)
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        #expect(data.count == 4436)
        #expect(hex == "5aa274f6a82f5cc461e3238f434dc5ebf85d92bdf99560ba437e5713aac92e6b")
    }
}

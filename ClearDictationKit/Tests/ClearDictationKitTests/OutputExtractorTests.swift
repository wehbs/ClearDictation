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

    @Test("Provider-tailored prompts match cloud SOTA, Apple Private Cloud, and Apple On-Device contracts")
    func providerTailoredPrompts() {
        let cloudPrompt = ClearDictationConstants.systemPrompt(for: .openAI)
        #expect(cloudPrompt == ClearDictationConstants.defaultSystemPrompt)
        #expect(cloudPrompt.contains("<output></output>"))
        #expect(cloudPrompt.contains("word or short phrase"))
        #expect(cloudPrompt.contains("Execute Self-Corrections"))

        let pccPrompt = ClearDictationConstants.systemPrompt(for: .applePrivateCloud)
        #expect(pccPrompt == ClearDictationConstants.applePrivateCloudSystemPrompt)
        #expect(!pccPrompt.contains("<output>"))
        #expect(pccPrompt.contains("Execute Self-Corrections"))
        #expect(pccPrompt.contains("word or short phrase"))
        #expect(pccPrompt.contains("EXAMPLES:"))

        let applePrompt = ClearDictationConstants.systemPrompt(for: .appleIntelligence)
        #expect(applePrompt == ClearDictationConstants.appleOnDeviceSystemPrompt)
        #expect(!applePrompt.contains("<output>"))
        #expect(applePrompt.contains("<transcript>"))
        #expect(applePrompt.contains("word or short phrase"))
        #expect(applePrompt.count < cloudPrompt.count / 2)
    }

    @Test("normalizeAppleCleanupOutput strips single outer wrapper without corrupting internal quotes or literal tags")
    func normalizeAppleCleanupOutputCases() {
        #expect(
            ClearDictationConstants.normalizeAppleCleanupOutput("\"Hello world.\"", rawTranscript: "hello world")
                == "Hello world."
        )
        #expect(
            ClearDictationConstants.normalizeAppleCleanupOutput(
                "\"Hello\" and \"world\"",
                rawTranscript: "hello and world"
            ) == "\"Hello\" and \"world\""
        )
        #expect(
            ClearDictationConstants.normalizeAppleCleanupOutput(
                "<output>Clean text.</output>",
                rawTranscript: "clean text"
            ) == "Clean text."
        )
        #expect(
            ClearDictationConstants.normalizeAppleCleanupOutput(
                "Write </output> to finish.",
                rawTranscript: "write slash output to finish"
            ) == "Write </output> to finish."
        )
    }
}

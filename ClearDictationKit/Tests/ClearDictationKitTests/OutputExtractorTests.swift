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

    @Test("Handles response without closing tag")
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

    @Test("Provider-tailored prompts match Apple Private Cloud, Clear Local, and OpenAI contracts")
    func providerTailoredPrompts() {
        let pccPrompt = ClearDictationConstants.systemPrompt(for: .applePrivateCloud)
        #expect(pccPrompt == ClearDictationConstants.applePrivateCloudSystemPrompt)
        #expect(!pccPrompt.contains("<output>"))
        #expect(pccPrompt.contains("Execute Self-Corrections"))
        #expect(pccPrompt.contains("<vocabulary_candidates>"))
        #expect(pccPrompt.contains("Spanglish"))
        #expect(pccPrompt.contains("EXAMPLES:"))

        let applePrompt = ClearDictationConstants.systemPrompt(for: .appleIntelligence)
        #expect(applePrompt == ClearDictationConstants.appleOnDeviceSystemPrompt)
        #expect(!applePrompt.contains("<output>"))
        #expect(applePrompt.contains("<transcript>"))
        #expect(applePrompt.contains("Spanglish"))
        #expect(applePrompt.count < pccPrompt.count)

        let localPrompt = ClearDictationConstants.systemPrompt(for: .localCleanup)
        #expect(localPrompt == LocalCleanupPromptBuilder.compactSystemPrompt)
        #expect(!localPrompt.isEmpty)

        let openAIPrompt = ClearDictationConstants.systemPrompt(for: .openAIFast)
        #expect(openAIPrompt.contains("code-switches mid-sentence"))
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
        #expect(
            ClearDictationConstants.normalizeAppleCleanupOutput(
                "Close the tag with </output>",
                rawTranscript: "close the tag with </output>"
            ) == "Close the tag with </output>"
        )
        #expect(
            ClearDictationConstants.normalizeAppleCleanupOutput(
                "<transcript>\nClean plain text.\n</transcript>",
                rawTranscript: "clean plain text"
            ) == "Clean plain text."
        )
        #expect(
            ClearDictationConstants.normalizeAppleCleanupOutput(
                "\u{201C}Smart quoted text.\u{201D}",
                rawTranscript: "smart quoted text"
            ) == "Smart quoted text."
        )
        #expect(
            ClearDictationConstants.normalizeAppleCleanupOutput(
                "\u{201C}First\u{201D} and \u{201C}second\u{201D}",
                rawTranscript: "first and second"
            ) == "\u{201C}First\u{201D} and \u{201C}second\u{201D}"
        )
    }

    @Test("A stray trailing </transcript> is removed from final and live text, but a dictated one is kept")
    func strayTrailingTranscriptTag() {
        let raw = "Yeah, you go to page one hundred two, and when you press the"
        #expect(
            LocalCleanupRuntime.normalizeOutput(
                "Yeah, you go to page 102, and when you press the\n</transcript>",
                rawTranscript: raw,
                config: .default
            ) == "Yeah, you go to page 102, and when you press the"
        )
        #expect(
            ClearDictationConstants.normalizeAppleCleanupOutput(
                "Close it with </transcript>",
                rawTranscript: "close it with </transcript>"
            ) == "Close it with </transcript>"
        )
        #expect(
            ClearDictationConstants.normalizeAppleCleanupOutput(
                "Close it with </transcript>",
                rawTranscript: "close it with slash transcript"
            ) == "Close it with </transcript>"
        )
        #expect(
            ClearDictationConstants.normalizeAppleCleanupOutput(
                "Write </transcript> to finish.",
                rawTranscript: "write the closing tag to finish"
            ) == "Write </transcript> to finish."
        )

        for partial in ["press the\n</", "press the\n</trans", "press the\n</transcript>"] {
            #expect(
                ClearDictationConstants.trimmingTrailingTranscriptTag(
                    partial, rawTranscript: raw, includingPartial: true
                ) == "press the"
            )
        }
        #expect(
            ClearDictationConstants.trimmingTrailingTranscriptTag(
                "keep it < 5", rawTranscript: raw, includingPartial: true
            ) == "keep it < 5"
        )
    }

    @Test("SingleUsePrewarmCache deduplicates within reuseWindow, enforces single-use, and expires stale slots")
    func singleUsePrewarmCacheLifecycle() {
        var cache = SingleUsePrewarmCache<String>()
        let t0 = ContinuousClock.now

        // Empty cache needs prewarm.
        #expect(cache.shouldPrewarm(for: "inst-A", now: t0, reuseWindow: .seconds(20)) == true)
        cache.store(session: "session-1", instructions: "inst-A", at: t0)

        // Same instructions within reuseWindow -> skip redundant burst prewarm.
        #expect(cache.shouldPrewarm(for: "inst-A", now: t0.advanced(by: .seconds(5)), reuseWindow: .seconds(20)) == false)
        // Past reuseWindow -> allow refresh.
        #expect(cache.shouldPrewarm(for: "inst-A", now: t0.advanced(by: .seconds(21)), reuseWindow: .seconds(20)) == true)
        // Different instructions -> must prewarm fresh.
        #expect(cache.shouldPrewarm(for: "inst-B", now: t0.advanced(by: .seconds(1)), reuseWindow: .seconds(20)) == true)

        // Single-use consumption: first take hits, second take misses (never leaks prior turn).
        #expect(cache.take(matching: "inst-A", now: t0.advanced(by: .seconds(10)), maxAge: .seconds(90)) == "session-1")
        #expect(cache.take(matching: "inst-A", now: t0.advanced(by: .seconds(11)), maxAge: .seconds(90)) == nil)

        // Mismatched instructions clears the stale slot.
        cache.store(session: "session-2", instructions: "inst-A", at: t0)
        #expect(cache.take(matching: "inst-B", now: t0.advanced(by: .seconds(2)), maxAge: .seconds(90)) == nil)
        #expect(cache.take(matching: "inst-A", now: t0.advanced(by: .seconds(3)), maxAge: .seconds(90)) == nil)

        // Expired slot returns nil and clears.
        cache.store(session: "session-3", instructions: "inst-A", at: t0)
        #expect(cache.take(matching: "inst-A", now: t0.advanced(by: .seconds(91)), maxAge: .seconds(90)) == nil)

        // Explicit clear drops cached session.
        cache.store(session: "session-4", instructions: "inst-A", at: t0)
        cache.clear()
        #expect(cache.take(matching: "inst-A", now: t0.advanced(by: .seconds(1)), maxAge: .seconds(90)) == nil)
    }

    @Test("ApplePrivateCloudCleaner preserves multiline URL snippets without escaping forward slashes")
    func pccMultilineSnippetPreservesUnescapedSlashes() {
        var config = DictationConfig.default
        config.provider = .applePrivateCloud
        config.snippets = [
            DictationSnippet(trigger: "calendar link", expansion: "Book here:\nhttps://cal.com/shamir/30min")
        ]
        let instructions = ApplePrivateCloudCleaner.buildInstructions(config: config)
        #expect(instructions.contains("https://cal.com/shamir/30min"))
        #expect(!instructions.contains("https:\\/\\/cal.com"))

        config.provider = .appleIntelligence
        let onDeviceInstructions = AppleOnDeviceCleaner.buildInstructions(
            config: config,
            for: "send my calendar link please"
        )
        #expect(onDeviceInstructions.contains("https://cal.com/shamir/30min"))
        #expect(!onDeviceInstructions.contains("https:\\/\\/cal.com"))
    }

    @Test("normalizeUnjoinedSpokenEmails joins unjoined spoken emails while protecting ordinary prose")
    func spokenEmailNormalizerHandlesEmailsAndProtectsProse() {
        // Real-world Apple On-Device outputs where local-part spelling was fixed but `at`/`dot` stayed unjoined.
        #expect(
            ClearDictationConstants.normalizeUnjoinedSpokenEmails(
                "send the email to astridwehbe at icloud dot com",
                rawTranscript: "Send the email to astridwebby at iCloud dot com."
            ) == "send the email to astridwehbe@icloud.com"
        )
        #expect(
            ClearDictationConstants.normalizeUnjoinedSpokenEmails(
                "send the email to conorwehbe at icloud.com",
                rawTranscript: "Send the email to connorwebby at iCloud.com."
            ) == "send the email to conorwehbe@icloud.com"
        )
        #expect(
            ClearDictationConstants.normalizeUnjoinedSpokenEmails(
                "Email dan dot chen at harbor studio dot io before 4pm.",
                rawTranscript: "email dan dot chen at harbor studio dot io before four pm"
            ) == "Email dan.chen@harborstudio.io before 4pm."
        )
        #expect(
            ClearDictationConstants.normalizeUnjoinedSpokenEmails(
                "Email support at silver creek health dot org about the lab results.",
                rawTranscript: "Email support at silver creek health dot org about the lab results."
            ) == "Email support@silvercreekhealth.org about the lab results."
        )
        #expect(
            ClearDictationConstants.normalizeUnjoinedSpokenEmails(
                "Send it to ops at mail dot red pine dot dev.",
                rawTranscript: "Send it to ops at mail dot red pine dot dev."
            ) == "Send it to ops@mail.redpine.dev."
        )
        #expect(
            ClearDictationConstants.normalizeUnjoinedSpokenEmails(
                "Forward to maya plus work at company dot co dot uk.",
                rawTranscript: "Forward to maya plus work at company dot co dot uk."
            ) == "Forward to maya+work@company.co.uk."
        )
        #expect(
            ClearDictationConstants.normalizeUnjoinedSpokenEmails(
                "Ping alex at gmail dot com.",
                rawTranscript: "Ping alex at gmail dot com."
            ) == "Ping alex@gmail.com."
        )

        // Prose false-positive guards: must NEVER turn ordinary sentences into emails.
        #expect(
            ClearDictationConstants.normalizeUnjoinedSpokenEmails(
                "Look at github.com right now.",
                rawTranscript: "Look at github.com right now."
            ) == "Look at github.com right now."
        )
        #expect(
            ClearDictationConstants.normalizeUnjoinedSpokenEmails(
                "Meet me at apple.com tomorrow.",
                rawTranscript: "Meet me at apple.com tomorrow."
            ) == "Meet me at apple.com tomorrow."
        )
        #expect(
            ClearDictationConstants.normalizeUnjoinedSpokenEmails(
                "Check the docs at swift.org.",
                rawTranscript: "Check the docs at swift.org."
            ) == "Check the docs at swift.org."
        )
        #expect(
            ClearDictationConstants.normalizeUnjoinedSpokenEmails(
                "Send the link at example.com.",
                rawTranscript: "Send the link at example.com."
            ) == "Send the link at example.com."
        )
        #expect(
            ClearDictationConstants.normalizeUnjoinedSpokenEmails(
                "We're staying at hotel.com tonight.",
                rawTranscript: "We're staying at hotel.com tonight."
            ) == "We're staying at hotel.com tonight."
        )
        #expect(
            ClearDictationConstants.normalizeUnjoinedSpokenEmails(
                "I work at apple.com.",
                rawTranscript: "I work at apple.com."
            ) == "I work at apple.com."
        )
        #expect(
            ClearDictationConstants.normalizeUnjoinedSpokenEmails(
                "Send to already@icloud.com.",
                rawTranscript: "Send to already@icloud.com."
            ) == "Send to already@icloud.com."
        )
    }
}

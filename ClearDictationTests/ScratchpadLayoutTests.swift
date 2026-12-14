import ClearDictationKit
import SwiftUI
import Testing
@testable import ClearDictation

@MainActor
struct ScratchpadLayoutTests {
    @Test("At maximum text size, ScratchpadFooter stays on a single row at narrow and wide widths")
    func accessibleFooter() {
        let suite = "test.cleardictation.scratchpad.\(UUID())"
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let model = AppViewModel(
            settingsStore: DictationSettingsStore(suiteName: suite),
            micPermission: .granted,
            isKeyboardEnabled: true,
            appleAvailability: .available,
            pccAvailability: .available(approachingLimit: false)
        )

        func height(at width: CGFloat) -> CGFloat {
            let footer = ScratchpadFooter(viewModel: model).dynamicTypeSize(.accessibility5)
            return UIHostingController(rootView: footer)
                .sizeThatFits(in: CGSize(width: width, height: CGFloat.greatestFiniteMagnitude))
                .height
        }

        // The closed Duo has 382 points before the editor's horizontal margins.
        let narrow = 382 - 2 * AppTheme.pageMargin
        let wide = CGFloat(620)
        model.playgroundText = "Sample"
        #expect(height(at: narrow) == height(at: wide))

        model.clearScratchpad()
        #expect(model.playgroundText.isEmpty)
        #expect(height(at: narrow) == height(at: wide))
    }
}

import ClearDictationKit
import SwiftUI
import Testing
@testable import ClearDictation

@MainActor
struct ScratchpadLayoutTests {
    @Test("At maximum text size, Done stays on one line and Undo has its own space")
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

        model.playgroundText = ""
        let doneOnly = height(at: narrow)
        model.showToast("Cleared", actionTitle: "Undo") { model.playgroundText = "Sample" }
        #expect(height(at: narrow) > doneOnly)
        #expect(height(at: narrow) == height(at: wide))
        model.performToastAction()
        #expect(model.playgroundText == "Sample")
        #expect(model.toastMessage == nil)
    }
}

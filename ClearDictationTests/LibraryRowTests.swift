import SwiftUI
import Testing
@testable import ClearDictation

@MainActor
struct LibraryRowTests {
    @Test("Long and single-line entries keep the same height as a title and subtitle",
          arguments: [DynamicTypeSize.large, .xxxLarge, .accessibility5])
    func uniformRowHeight(size: DynamicTypeSize) {
        func height(_ row: LibraryRowLabel) -> CGFloat {
            UIHostingController(rootView: row.dynamicTypeSize(size))
                .sizeThatFits(in: CGSize(width: 280, height: CGFloat.greatestFiniteMagnitude))
                .height
        }

        let reference = height(LibraryRowLabel(title: "AirDrop", detail: "Apple file transfer"))
        let longText = String(repeating: "A long entry that would otherwise wrap.\n", count: 5)
        #expect(reference > 0)
        #expect(height(LibraryRowLabel(title: "SwiftUI", detail: "")) == reference)
        #expect(height(LibraryRowLabel(title: longText, detail: "")) == reference)
        #expect(height(LibraryRowLabel(title: longText, detail: longText)) == reference)
        #expect(height(LibraryRowLabel(title: longText, detail: "Today", showsChevron: false)) == reference)
    }

    @Test("Rows with unbounded detailLineLimit wrap long fallback reasons at larger text sizes",
          arguments: [DynamicTypeSize.xxLarge, .accessibility3, .accessibility5])
    func wrappedFallbackSubtitleExpandsRowHeight(size: DynamicTypeSize) {
        func height(_ row: LibraryRowLabel) -> CGFloat {
            UIHostingController(rootView: row.dynamicTypeSize(size))
                .sizeThatFits(in: CGSize(width: 280, height: CGFloat.greatestFiniteMagnitude))
                .height
        }

        let singleLine = height(LibraryRowLabel(
            title: "We should head down to the lobby.",
            detail: "2 min ago · Raw · No Connection",
            showsChevron: false,
            detailLineLimit: 1
        ))
        let wrapped = height(LibraryRowLabel(
            title: "We should head down to the lobby.",
            detail: "Yesterday at 10:42 PM · On-Device · Private Cloud Quota Reached",
            showsChevron: false,
            detailLineLimit: nil
        ))
        #expect(wrapped > singleLine)
    }
}

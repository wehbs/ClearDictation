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
}

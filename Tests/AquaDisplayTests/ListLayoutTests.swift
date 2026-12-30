import CoreGraphics
import Foundation
import Testing

@testable import AquaDisplay

struct ListLayoutTests {
    @Test func centersTheColumnAndKeepsItsWidthInAWiderView() {
        var layout = ListLayout(maxWidth: 600, horizontalPadding: 16)
        layout.setViewportWidth(1_000)
        #expect(layout.columnWidth == 600)
        #expect(layout.columnX == 200)
        #expect(layout.columnWidth(for: 1_200) == 600)
        #expect(layout.columnWidth(for: 500) == 468)
    }
}

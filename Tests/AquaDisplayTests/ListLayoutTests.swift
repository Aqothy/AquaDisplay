import CoreGraphics
import Foundation
import Testing

@testable import AquaDisplay

struct ListLayoutTests {
    @Test func centersConstrainedColumnAndOnlyInvalidatesWhenItsWidthChanges() {
        var layout = ListLayout(maxWidth: 600, horizontalPadding: 16)
        layout.setViewportWidth(1_000)
        #expect(layout.columnWidth == 600)
        #expect(layout.columnX == 200)
        #expect(!layout.invalidatesItemSizes(whenViewportWidthChangesFrom: 1_000, to: 1_200))
        #expect(layout.invalidatesItemSizes(whenViewportWidthChangesFrom: 1_000, to: 500))
    }
}

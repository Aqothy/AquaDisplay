import CoreText
import Foundation

/// How many times longer than usual the random tests run.
let fuzzScale = max(1, Int(ProcessInfo.processInfo.environment["AQUADISPLAY_FUZZ_SCALE"] ?? "") ?? 1)

/// The text that is hard to lay out, for every test that builds random text. Both test targets compile it.
enum HardText {
    static let pieces = [
        "alpha ", "of ", "beta-gamma ", "12:34 ", "$(.5) ", "AVToWaVe ", "office fluffy ", "a\tb ", "\t", "   ",
        "superlongunbrokenidentifier0123456789 ", "https://AV.To/WaVe+12:30/office/by=Pathé?q=(fluffy)&x=A:B/T.o-V,a ", "AV.To/WaVe+12:30:T.o-V,a?AT:AV=(fluffy)&x=A:B.T:o,Yo ", "line\nnext ", "\n", "\r\n", "\u{2028}",
        "café ", "e\u{301}a ", "Кириллица ", "«quoted» ", "— ", "日本語", "한국어 ", "हिन्दी ", "กู้ ",
        "مرحبا ", "بِسْمِ ", "بالعالم ", "שלום ", "👩🏽‍💻 ", "👨‍👩‍👧", "🇨🇦 ",
        "\u{2068}bar\u{2069} ", "\u{200E}", "foo\u{2060}bar ", "\u{FEFF}", "10\u{A0}km\u{A0} ", "\u{A0} ",
    ]
}

extension CTLine {
    /// How wide Core Text says the visible text is. It has two ways to leave out the spaces at the end, and
    /// for right-to-left text neither is always right: one misses some, the other counts spaces inside.
    func visibleWidths(isRTL: Bool) -> [CGFloat] {
        let total = CTLineGetTypographicBounds(self, nil, nil, nil)
        let trimmed = total - CTLineGetTrailingWhitespaceWidth(self)
        return isRTL ? [trimmed, total - CTLineGetPenOffsetForFlush(self, 1, total)] : [trimmed]
    }
}

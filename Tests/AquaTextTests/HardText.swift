/// The text that is hard to lay out, for every test that builds random text. Both test targets compile it.
enum HardText {
    static let pieces = [
        "alpha ", "of ", "beta-gamma ", "12:34 ", "$(.5) ", "AVToWaVe ", "office fluffy ", "a\tb ", "\t", "   ",
        "superlongunbrokenidentifier0123456789 ", "line\nnext ", "\n", "\r\n", "\u{2028}",
        "café ", "e\u{301}a ", "Кириллица ", "«quoted» ", "— ", "日本語", "한국어 ", "हिन्दी ", "กู้ ",
        "مرحبا ", "بِسْمِ ", "بالعالم ", "שלום ", "👩🏽‍💻 ", "👨‍👩‍👧", "🇨🇦 ",
        "\u{2068}bar\u{2069} ", "\u{200E}", "foo\u{2060}bar ", "\u{FEFF}",
    ]
}

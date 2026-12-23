import CoreGraphics
import CoreText
import Foundation

@testable import AquaDisplay
@testable import AquaText

// `aqua-bench fastpaths [corpus]`: prepare, fit, draw, and query times per message over hundreds of distinct
// messages, each prepared once, so process-wide caches see the reuse a chat sees and no more.

struct SplitMix64: RandomNumberGenerator {
    private var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

private let english = [
    "The quick fix is to move the state into a separate actor so the main thread never waits.",
    "You can pass the configuration at init time, which keeps the view model free of side effects.",
    "In practice, most apps only need two or three of these options, so start with the defaults.",
    "If the request fails with a 429, back off exponentially and retry after the delay in the header.",
    "Here is what changed between version 2.3 and 2.4: the cache now evicts by size, not by count.",
    "Note that this approach costs about 12% more memory, but it halves the time to first paint.",
    "First, check whether the file exists; then read it in chunks of 64 KB (65,536 bytes) at a time.",
    "Yes, that works, although it's slower when the list has more than ten thousand rows.",
    "Let me know if you'd like a version that also handles time zones and daylight-saving changes!",
    "The function returns nil when the input is empty, and throws when it can't be decoded.",
    "Most of the cost is in layout, not drawing, so measuring once and caching the result helps.",
    "Try running it with --verbose to see each step, and compare the output with the expected log.",
]
private let accented = [
    "La réunion de jeudi a été déplacée à vendredi matin, à cause des travaux dans le bâtiment.",
    "Für die Größenänderung müssen Sie zuerst die Ansicht schließen und danach neu öffnen.",
    "El niño comió paella en la playa mientras su abuela leía el periódico del sábado.",
    "Tiếng Việt có nhiều dấu thanh, và mỗi từ thường chỉ có một âm tiết ngắn gọn.",
    "Ça dépend du contexte : en général, on évite les accès réseau sur le fil principal.",
    "Die Übersetzung ist fast fertig, nur die Fußnoten fehlen noch für Kapitel drei.",
]
private let cyrillic = [
    "Чтобы ускорить загрузку, сначала покажите кэшированные данные, а затем обновите их из сети.",
    "Эта функция возвращает пустой массив, если в списке нет ни одного подходящего элемента.",
    "Мы протестировали приложение на старых устройствах, и прокрутка осталась плавной.",
    "Ελέγξτε ότι η σύνδεση είναι ενεργή πριν ξεκινήσετε τη μεταφορά των αρχείων.",
]
private let cjk = [
    "这个问题的原因是主线程在等待网络请求完成，所以界面会卡顿。",
    "你可以先把数据缓存在本地，然后在后台更新，这样用户就不会看到空白页面。",
    "このアプリは起動時に設定ファイルを読み込み、必要に応じてサーバーと同期します。",
    "スクロールが遅い場合は、まずレイアウトの計算を減らしてみてください。",
    "한국어 문장은 띄어쓰기가 있어서 줄 바꿈이 단어 단위로 일어납니다.",
]
private let rtl = [
    "يمكنك حفظ البيانات محليا ثم تحديثها في الخلفية حتى لا يرى المستخدم صفحة فارغة.",
    "هذه الدالة تعيد قائمة فارغة إذا لم يكن هناك أي عنصر مطابق في البيانات.",
    "אפשר לשמור את הנתונים במטמון ולעדכן אותם ברקע כדי שהממשק יישאר מהיר.",
]
private let indic = [
    "यह फ़ंक्शन खाली सूची लौटाता है जब कोई मेल खाने वाला तत्व नहीं मिलता।",
    "ภาษาไทยไม่มีการเว้นวรรคระหว่างคำดังนั้นการตัดบรรทัดต้องใช้พจนานุกรม",
]
private let emoji = [
    "Great job on the release 🎉 the new onboarding flow feels much smoother 👍🏽",
    "Shipping tomorrow 🚀 if the tests pass; otherwise Friday 🤞",
    "The team 👨‍👩‍👧 vote was 5 to 2 ✅ so we go with the second design 🇨🇦",
    "I love this ❤️ but the dark mode colors need another pass 🌙",
]
private let urls = [
    "See https://developer.apple.com/documentation/coretext/ctframesetter/1499418-ctframesettersuggestframesizewithconstraints for details.",
    "Commit 3f9c2e7a1b5d4c8e9f0a1b2c3d4e5f6a7b8c9d0e fixed it; the branch is feature/async-layout-pipeline-with-cancellation.",
    "Run defaults write com.example.app NSApplicationCrashOnExceptions -bool YES before reproducing.",
]
private let swiftCode = """
    func prepare(_ items: [Item], width: CGFloat) async throws -> [Prepared] {
        let constraint = Constraint(width: width, height: .infinity)
        return try await withThrowingTaskGroup(of: (Int, Prepared).self) { group in
            for (index, item) in items.enumerated() {
                group.addTask { (index, try item.prepare(for: constraint)) }
            }
            var results = [Prepared?](repeating: nil, count: items.count)
            for try await (index, prepared) in group { results[index] = prepared }
            return results.compactMap { $0 }  // keeps order
        }
    }
    """

private struct Corpus {
    let name: String
    let messages: [StyledText]
    var options = TextLayoutOptions()
    var isCode = false
    var code: [String] = []
}

private func messages(
    _ sentences: [String], count: Int, seed: UInt64, perMessage: ClosedRange<Int> = 2...6,
    prefix: String = "", font: TextFont = .system()
) -> [StyledText] {
    var rng = SplitMix64(seed: seed)
    return (0..<count).map { k in
        let n = perMessage.lowerBound + Int(rng.next() % UInt64(perMessage.count))
        var paragraphs: [String] = []
        var current: [String] = []
        for _ in 0..<n {
            current.append(sentences[Int(rng.next() % UInt64(sentences.count))])
            if rng.next() % 3 == 0 { paragraphs.append(current.joined(separator: " ")); current = [] }
        }
        if !current.isEmpty { paragraphs.append(current.joined(separator: " ")) }
        // A number per message keeps every message distinct, as real ones are.
        return StyledText(prefix + "\(k). " + paragraphs.joined(separator: "\n"), font: font)
    }
}

/// Chat markdown: prose with bold words, inline code and links as separate runs.
private func markdownMessages(count: Int, seed: UInt64) -> [StyledText] {
    var rng = SplitMix64(seed: seed)
    let body = TextFont.system()
    let bold = body.with(bold: true, italic: false)
    let mono = TextFont.monospaced(size: 13)
    return (0..<count).map { k in
        var s = StyledText()
        s.append("\(k). ", font: body)
        for _ in 0..<(3 + Int(rng.next() % 4)) {
            let sentence = english[Int(rng.next() % UInt64(english.count))]
            var words = sentence.split(separator: " ").map(String.init)
            let w = Int(rng.next() % UInt64(words.count))
            for (i, word) in words.enumerated() {
                let text = (i == 0 ? "" : " ")
                if i == w, rng.next() % 2 == 0 {
                    s.append(text, font: body)
                    s.append(word, font: rng.next() % 2 == 0 ? bold : mono)
                } else {
                    s.append(text + word, font: body)
                }
            }
            words.removeAll()
            s.append(rng.next() % 4 == 0 ? "\n" : " ", font: body)
        }
        return s
    }
}

/// Latin prose whose accented words are invented and almost never repeat: the sparse word cache's
/// worst case (every lookup misses and the cache fills, then stays full).
private func freshVocabulary(count: Int, seed: UInt64) -> [StyledText] {
    var rng = SplitMix64(seed: seed)
    let syllables = ["ré", "pa", "ti", "çon", "mè", "lu", "gë", "ño", "sa", "vé", "dou", "rî", "ka", "bö", "ne"]
    let plain = ["the", "and", "of", "to", "in", "is", "for", "with", "this", "that", "on", "it"]
    return (0..<count).map { k in
        var words: [String] = ["\(k)."]
        for _ in 0..<(40 + Int(rng.next() % 60)) {
            if rng.next() % 4 == 0 {
                words.append((0..<(2 + Int(rng.next() % 3))).map { _ in syllables[Int(rng.next() % UInt64(syllables.count))] }.joined())
            } else {
                words.append(plain[Int(rng.next() % UInt64(plain.count))])
            }
        }
        return StyledText(words.joined(separator: " "), font: .system())
    }
}

private func corpora(count: Int) -> [Corpus] {
    var codeLines: [String] = []
    for k in 0..<count {
        codeLines.append("// file \(k)\n" + swiftCode.replacingOccurrences(of: "items", with: "items\(k)"))
    }
    var json: [String] = []
    for k in 0..<max(1, count / 10) {
        let fields = (0..<120).map { "\"key\($0)_\(k)\":\"value \($0)\"" }.joined(separator: ",")
        json.append("{" + fields + "}")
    }
    return [
        Corpus(name: "english", messages: messages(english, count: count, seed: 1)),
        Corpus(name: "markdown", messages: markdownMessages(count: count, seed: 2)),
        Corpus(name: "accented", messages: messages(accented + english, count: count, seed: 3)),
        Corpus(name: "emoji", messages: messages(emoji + english, count: count, seed: 4)),
        Corpus(name: "cyrillic", messages: messages(cyrillic, count: count, seed: 5)),
        Corpus(name: "cjk", messages: messages(cjk, count: count, seed: 6)),
        Corpus(name: "rtl", messages: messages(rtl, count: count, seed: 7)),
        Corpus(name: "indic-thai", messages: messages(indic, count: count, seed: 8)),
        Corpus(name: "accent-new", messages: freshVocabulary(count: count, seed: 11)),
        // One long paragraph each, mostly Cyrillic with a 2,500-character ASCII stretch: the case
        // the measurer's ASCII-window shortcut served (paragraphs over 2,048 units, >= 50% non-ASCII).
        Corpus(name: "long-mixed", messages: (0..<max(1, count / 10)).map { k in
            let ascii = String(repeating: "the value of x is computed from y and z; ", count: 60)
            let cyr = String(repeating: cyrillic[k % 3] + " ", count: 40)
            return StyledText("\(k) " + cyr + ascii + cyr, font: .system())
        }),
        Corpus(name: "didot", messages: messages(english, count: count, seed: 12,
            font: TextFont(font: CTFontCreateWithName("Didot" as CFString, 15, nil)))),
        Corpus(name: "urls", messages: messages(urls + english, count: count, seed: 9)),
        // A pasted key or data URL, which breaks inside on every line, beside a character that isn't ASCII.
        Corpus(name: "tokens", messages: (0..<max(1, count / 10)).map { k in
            StyledText("Here’s the key: " + String(repeating: "aGVsbG8/\(k)+dA", count: 400), font: .system())
        }),
        Corpus(name: "bom", messages: messages(english, count: count, seed: 10, prefix: "\u{FEFF}")),
        Corpus(name: "code", messages: [], isCode: true, code: codeLines),
        Corpus(name: "json-wide", messages: [], isCode: true, code: json),
    ]
}

private func bitmap(_ size: CGSize) -> CGContext? {
    let w = max(1, Int(size.width * 2)), h = max(1, Int(min(size.height, 4000) * 2))
    let ctx = CGContext(
        data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
        space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
    ctx?.translateBy(x: 0, y: CGFloat(h))
    ctx?.scaleBy(x: 2, y: -2)
    return ctx
}

@MainActor func runFastPaths() {
    let args = CommandLine.arguments.dropFirst(2)
    let only = args.first
    // Warm the font tables the corpora use, as an app's first message would.
    for font in [TextFont.system(), .system().with(bold: true, italic: false), .monospaced(size: 13)] {
        _ = TextLayoutEngine.layout(StyledText("warm up", font: font), width: 300)
    }
    let colors = DisplayContext().colors
    var sink = 0
    for corpus in corpora(count: 600) where only == nil || corpus.name == only {
        var prepared: [PreparedText] = []
        let clock = ContinuousClock()
        let prep = clock.measure {
            if corpus.isCode {
                prepared = corpus.code.map { PreparedText(code: $0, font: .monospaced(size: 13)) }
            } else {
                prepared = corpus.messages.map { PreparedText($0, options: corpus.options) }
            }
        }
        var layouts: [TextLayout] = []
        let fit = clock.measure {
            for width: CGFloat in [320, 680] {
                layouts = prepared.map { $0.fit(width: width) }
                sink &+= layouts.count
            }
        }
        let drawn = layouts.prefix(200)
        let contexts = drawn.map { bitmap($0.size) }
        let draw = clock.measure {
            for (layout, ctx) in zip(drawn, contexts) {
                guard let ctx else { continue }
                TextRenderer.draw(
                    layout, at: .zero, clip: CGRect(origin: .zero, size: layout.size), colors: colors, in: ctx)
            }
        }
        var rng = SplitMix64(seed: 77)
        let query = clock.measure {
            for layout in drawn {
                for _ in 0..<20 {
                    let p = CGPoint(
                        x: CGFloat(rng.next() % 700), y: CGFloat(rng.next() % UInt64(max(1, layout.size.height))))
                    sink &+= layout.offset(closestTo: p)
                    sink &+= Int(layout.caretRect(for: Int(rng.next() % UInt64(layout.length + 1)))?.minX ?? 0)
                }
            }
        }
        for (stage, time, count) in [
            ("prepare", prep, prepared.count), ("fit", fit, 2 * prepared.count), ("draw", draw, drawn.count),
            ("query", query, drawn.count),
        ] {
            let each = time / .microseconds(1) / Double(count)
            print(String(format: "%-44@ %10.3f us  (min %.3f)", "\(corpus.name) \(stage)" as NSString, each, each))
        }
    }
    if sink == 42 { print("") }
}

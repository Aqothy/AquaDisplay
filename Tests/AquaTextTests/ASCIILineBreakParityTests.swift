import CoreFoundation
import Foundation
import Testing

@testable import AquaText

struct ASCIILineBreakParityTests {
    private static let classSamples = Array("\n ()}\"!/.-|$%1a".utf16)
    private static let pairContexts = Array("a1 (".utf16)
    private static let alphabet = [UInt16(0x0A), UInt16(0x0D)] + Array(UInt16(0x20)...UInt16(0x7E))

    private static func expectSystemBreaks(_ units: [UInt16]) {
        let text = String(decoding: units, as: UTF16.self)
        var styled = StyledText()
        styled.append(text, font: TextTestFonts.body, style: TextRunStyle())
        let fast = PreparedText(styled, options: .init(lineSpacing: 0)).paragraphs[0].segments
            .filter(\.isPrimaryOpp).map { Int($0.end) }
        var tokenizer: CFStringTokenizer?
        let system = PreparedText.tokenizeRange(
            text as NSString, range: CFRange(location: 0, length: units.count), reusable: &tokenizer
        )
        if fast != system, let at = Set(fast).symmetricDifference(system).min() {
            let context = units[max(0, at - 12)..<min(units.count, at + 12)]
            Issue.record(
                "break at \(at) differs in \(String(decoding: context, as: UTF16.self).debugDescription)"
            )
        }
    }

    // A newline resets line-break state, so many sequences are checked as lines of one text.
    @Test(arguments: classSamples)
    func everyFiveClassSequenceBreaksLikeTheSystem(first a: UInt16) {
        let samples = Self.classSamples
        var units: [UInt16] = []
        units.reserveCapacity(samples.count * samples.count * samples.count * samples.count * 6)
        for b in samples {
            for c in samples {
                for d in samples {
                    for e in samples { units += [a, b, c, d, e, 0x0A] }
                }
            }
        }
        Self.expectSystemBreaks(units)
    }

    @Test(arguments: pairContexts)
    func everyCharacterPairBreaksLikeTheSystem(before: UInt16) {
        let contexts = Self.pairContexts
        var units: [UInt16] = []
        units.reserveCapacity(Self.alphabet.count * Self.alphabet.count * contexts.count * 5)
        for x in Self.alphabet {
            for y in Self.alphabet {
                for after in contexts { units += [before, x, y, after, 0x0A] }
            }
        }
        Self.expectSystemBreaks(units)
    }

    @Test(arguments: 0..<4) func randomTextBreaksLikeTheSystem(seed: UInt64) {
        var rng = TextTestRNG(seed: 0xA5C1_1000 ^ seed)
        let words = Array("abcdefghijklmnopqrstuvwxyzABCXYZ".utf16)
        let digits = Array("0123456789".utf16)
        for _ in 0..<1_000 {
            var units: [UInt16] = []
            for _ in 0..<rng.int(in: 1..<400) {
                switch rng.int(in: 0..<10) {
                case 0..<4: units.append(rng.pick(words))
                case 4, 5: units.append(rng.pick(digits))
                case 6: units.append(0x20)
                default: units.append(rng.pick(Self.alphabet))
                }
            }
            Self.expectSystemBreaks(units)
        }
    }
}

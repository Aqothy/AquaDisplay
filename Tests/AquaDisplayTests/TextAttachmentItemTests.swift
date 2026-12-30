import CoreGraphics
import Foundation
import Testing

@testable import AquaDisplay
@testable import AquaText

#if os(macOS)
    import AppKit
#endif

/// ``HostHistoryTests`` checks that attachments show where they should.
@Suite(.serialized)
@MainActor
struct TextAttachmentItemTests {
    private struct Chip: TextAttachmentDrawing {
        func draw(in rect: CGRect, of context: CGContext, color: CGColor, colors: any TextColorResolving) {}
    }

    /// Texts under each other in one item.
    private struct Texts: AccessibleDisplayItem, SelectableDisplayItem, Equatable {
        struct Prepared: SelectablePreparedItem {
            let textSegments: [TextSegment]
            let selectableString: String
            let size: CGSize
            func draw(in context: CGContext, clip: CGRect, displayContext: DisplayContext) {}
        }

        let id: String
        let texts: [StyledText]
        private var text: String { texts.map(\.text).joined(separator: "\n") }

        func selectableUTF16Length(context: DisplayContext) -> Int? { text.utf16.count }
        func selectableText(context: DisplayContext) -> String? { text }
        func accessibilityDescriptor(context: DisplayContext) -> DisplayAccessibilityDescriptor? {
            DisplayAccessibilityDescriptor(label: texts.map { $0.plainText() }.joined(separator: "\n"))
        }
        func estimatedSize(for constraint: DisplaySizeConstraint, context: DisplayContext) -> CGSize {
            CGSize(width: constraint.width, height: 100)
        }
        func prepare(
            for constraint: DisplaySizeConstraint, context: DisplayContext, previous: DisplayPreviousPrepared?
        ) -> any DisplayPreparedItem {
            var (segments, height) = ([TextSegment](), CGFloat(0))
            for text in texts {
                let layout = TextLayoutEngine.layout(text, width: constraint.width)
                let start = segments.last.map { $0.end + 1 } ?? 0
                segments.append(TextSegment(layout: layout, origin: CGPoint(x: 0, y: height), start: start))
                height += layout.size.height
            }
            return Prepared(
                textSegments: segments, selectableString: text, size: CGSize(width: constraint.width, height: height))
        }
    }

    /// Texts with attachments, and the same ones with the words of each typed in its place.
    private static func texts(_ rng: inout TestRNG) -> [(attached: StyledText, typed: StyledText)] {
        (0..<5).map { _ in
            var (attached, typed) = (StyledText(), StyledText())
            for part in 0..<rng.int(in: 1..<12) {
                let word = rng.pick(["word ", "é👩‍👩‍👧 ", "日本語", "שלום ", "a long piece of text that wraps ", "\n", "x² + 1"])
                let link = rng.chance(40) ? URL(string: "https://example.com/\(rng.chance(50) ? 0 : part)") : nil
                let style = { (text: inout StyledText) in
                    TextRunStyle(linkIndex: link.map { text.link($0) })
                }
                if rng.chance(50) {
                    let size = CGSize(width: rng.int(in: 4..<60), height: rng.int(in: 4..<30))
                    let content: (any TextAttachmentContent)? = rng.pick([nil, Chip(), AttachedImage(source: .key("1"))])
                    let attachment = TextAttachment(size: size, centeredIn: .system(size: 14), text: word, content: content)
                    attached.append(attachment, font: .system(size: 14), style: style(&attached))
                } else {
                    attached.append(word, font: .system(size: 14), style: style(&attached))
                }
                typed.append(word, font: .system(size: 14), style: style(&typed))
            }
            return (attached, typed)
        }
    }

    /// VoiceOver is told the same as if the words of an attachment were typed, and Copy takes the same.
    @Test(arguments: 0..<UInt64(5 * ReaderInputTests.scale))
    func attachmentsAreReadAndCopiedAsTheirWords(seed: UInt64) async throws {
        var rng = TestRNG(seed: seed)
        let texts = Self.texts(&rng)
        func rig(_ texts: [StyledText]) async -> HostRig {
            await ReaderInputTests.makeRig(texts.enumerated().map { TextItem(id: "\($0)", styledText: $1) })
        }
        let (attached, typed) = (await rig(texts.map(\.attached)), await rig(texts.map(\.typed)))
        defer {
            attached.detach()
            typed.detach()
        }
        for rig in [attached, typed] {
            let selected = rig.controller.firstTextPosition.flatMap { first in rig.controller.lastTextPosition.map { (first, $0) } }
            rig.controller.setSelection(selected.map { DisplaySelection(anchor: $0, focus: $1) })
        }
        #expect(attached.controller.selectedText() == typed.controller.selectedText())
        let (rows, expected) = (ReaderInputTests.elements(attached), ReaderInputTests.elements(typed))
        #expect(rows.map(ReaderInputTests.spoken) == expected.map(ReaderInputTests.spoken))
        #expect(
            rows.map { $0.links.map(ReaderInputTests.name(ofLink:)) }
                == expected.map { $0.links.map(ReaderInputTests.name(ofLink:)) })
        // One item of all the texts has the same links.
        let joined = await ReaderInputTests.makeRig([Texts(id: "all", texts: texts.map(\.attached))])
        defer { joined.detach() }
        let row = try #require(ReaderInputTests.elements(joined).first)
        #expect(row.links.map(ReaderInputTests.name(ofLink:)) == expected.flatMap { $0.links.map(ReaderInputTests.name(ofLink:)) })
        #if os(macOS)
            #expect(row.linkPlaces.map { row.accessibilityString(for: $0) } == row.links.map { $0.accessibilityLabel() })
            for ((row, other), text) in zip(zip(rows, expected), texts) {
                #expect(ReaderInputTests.marks(row) == ReaderInputTests.marks(other))
                var place = 0
                for run in text.attached.runs {
                    for offset in run.range {
                        // Each character in the words of an attachment is where that is.
                        let rects = attached.controller.textRects(offset..<offset + 1, inItem: row.accessibilityIdentifier()) { _ in 0 }
                        let area = attached.view.convert(rects.reduce(.null) { $0.union($1) }, to: nil)
                        for _ in 0..<(run.style.attachment?.text.utf16.count ?? 1) {
                            let frame = row.accessibilityFrame(for: NSRange(location: place, length: 1))
                            #expect(rects.isEmpty || frame == attached.window.convertToScreen(area))
                            place += 1
                        }
                    }
                }
                #expect(place == row.accessibilityNumberOfCharacters())
            }
        #endif
    }

    /// An item of several texts shows the attachments of all.
    @Test func slotsAreWhereTheTextsAre() {
        var text = StyledText("a ", font: .system())
        let size = CGSize(width: 30, height: 40)
        text.append(TextAttachment(size: size, content: AttachedImage(source: .key("k"))), font: .system())
        text.append(TextAttachment(size: size, content: AttachedView(reuseIdentifier: "chip", payload: 7)), font: .system())
        text.append(TextAttachment(size: size, content: Chip()), font: .system())
        let layout = TextLayoutEngine.layout(text, width: 300)
        let slots = TextAttachmentSlots([
            TextSegment(layout: layout, origin: .zero, start: 0),
            TextSegment(layout: layout, origin: CGPoint(x: 5, y: 60), start: layout.length),
        ])
        let x = layout.attachments[0].frame.minX.rounded()
        #expect(slots.images.map(\.frame) == [CGRect(x: x, y: 0, width: 30, height: 40), CGRect(x: x + 5, y: 60, width: 30, height: 40)])
        #expect(slots.overlays.map(\.frame.minX) == [x + 30, x + 35])
        #expect(slots.overlays.map { $0.payload as? Int } == [7, 7])
        #expect(Set(slots.images.map(\.id) + slots.overlays.map(\.id)).count == 4)
    }

    /// Also around attachments without words, and in items of several texts.
    @Test(arguments: 0..<UInt64(4 * ReaderInputTests.scale))
    func readTextFindsItsPlaces(seed: UInt64) throws {
        var rng = TestRNG(seed: seed)
        for _ in 0..<20 {
            // What each character of the item stands for.
            var (words, texts) = ([String](), [StyledText]())
            for _ in 0..<rng.int(in: 1..<4) {
                var text = StyledText()
                if !texts.isEmpty { words.append("\n") }
                for _ in 0..<rng.int(in: 1..<7) {
                    words.append(rng.pick(["", "a", "a cat", "👩🏽‍💻"]))
                    text.append(TextAttachment(size: .zero, text: words.last ?? ""), font: .system())
                    if rng.chance(60) {
                        words.append("b")
                        text.append("b", font: .system())
                    }
                }
                texts.append(text)
            }
            let item = Texts(id: "", texts: texts)
            let prepared = item.prepare(for: DisplaySizeConstraint(width: 100), context: DisplayContext(), previous: nil)
            let read = DisplayController.ReadText(try #require(prepared as? Texts.Prepared))
            #expect(read.text == words.joined())
            for start in words.indices {
                for end in start..<words.count {
                    let place = read.range(of: start..<end + 1)
                    #expect((read.text as NSString).substring(with: place) == words[start...end].joined())
                    guard !words[start].isEmpty, !words[end].isEmpty else { continue }
                    #expect(read.ownRange(of: place) == start..<end + 1)
                }
            }
        }
    }
}

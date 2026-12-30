import CoreGraphics
import Foundation
import Testing

@testable import AquaDisplay
@testable import AquaText

#if os(macOS)
    import AppKit
    private typealias PlatformFont = NSFont
#else
    import UIKit
    private typealias PlatformFont = UIFont
#endif

/// What VoiceOver is told, beside what Apple's own views tell it.
extension ReaderInputTests {
    /// Reads a chat as VoiceOver does at its worst: it keeps the list it was given until it is told of another, and
    /// scrolls no further than it must. Every row must follow the one before it, and its buttons must follow the row.
    @Test(arguments: 0..<3 * scale)
    func voiceOverReadsEveryRowAndButton(seed: Int) async {
        var rng = TestRNG(seed: UInt64(seed))
        let rows = (0..<60).map {
            ChatRow(id: "row \($0)", height: rng.pick([20, 45, 130, 700]), buttons: rng.pick([0, 0, 1, 2]))
        }
        let rig = await Self.makeRig(rows)
        defer { rig.detach() }
        #if os(macOS)
            rig.view.overlayHost.isVoiceOverOn = { seed.isMultiple(of: 2) }
        #endif
        rig.view.overlayProvider = Buttons()
        _ = await rig.settle()

        var given: [NSObject]?
        #if os(iOS)
            rig.view.contentView.onAccessibleElementsChange = { given = nil }
        #endif
        var current: NSObject?
        var read: [String] = []
        while read.count < 1_000 {
            let elements = given ?? Self.elementsForVoiceOver(rig)
            #if os(iOS)
                given = elements
            #endif
            let next = current.map { current in elements.firstIndex { $0 === current }.map { $0 + 1 } ?? elements.count } ?? 0
            guard next < elements.count else { break }
            current = elements[next]
            read.append(Self.label(of: elements[next]))
            guard let row = rows.firstIndex(where: { ([$0.id] + $0.buttonIDs).contains(read[read.count - 1]) }) else { break }
            let frame = rig.controller.layout.frame(forItemAt: row)
            let isButton = read[read.count - 1] != rows[row].id
            let top = rig.controller.viewportTop
            let shown = isButton ? max(top, frame.maxY - 300) : min(max(top, min(frame.minY, frame.maxY - 300)), frame.minY)
            if shown != top { rig.scroll(to: shown) }
            rig.layOut()
        }
        #expect(read == rows.flatMap { [$0.id] + $0.buttonIDs })
    }

    /// VoiceOver must find the same links in a text as in Apple's text view, where they are drawn, and open them.
    @Test(arguments: 0..<UInt64(5 * scale))
    func voiceOverFindsTheLinksThatApplesTextViewHas(seed: UInt64) async throws {
        var rng = TestRNG(seed: seed)
        let texts = (0..<5).map { _ in
            let text = NSMutableAttributedString()
            for part in 0..<rng.int(in: 1..<12) {
                let word = rng.pick(["word ", "two words ", "é👩‍👩‍👧 ", "日本語", "שלום ", "a long piece of text that wraps "])
                let bold = rng.chance(30)
                var style: [NSAttributedString.Key: Any] = [
                    .font: PlatformFont.systemFont(ofSize: 14, weight: bold ? .bold : .regular)
                ]
                if rng.chance(40) { style[.link] = URL(string: "https://example.com/\(rng.chance(50) ? 0 : part)") }
                text.append(NSAttributedString(string: word, attributes: style))
            }
            return text
        }
        let rig = await Self.makeRig(
            texts.enumerated().map {
                TextItem(id: "\($0)", styledText: StyledText(attributedString: $1, defaultFont: .system(size: 14)))
            })
        defer { rig.detach() }
        var opened: [URL] = []
        rig.view.onTapItem = { id, point in
            let origin = rig.controller.itemIndex.index(for: id).map { rig.controller.layout.frame(forItemAt: $0).origin }
            let there = CGPoint(x: point.x + (origin?.x ?? 0), y: point.y + (origin?.y ?? 0))
            if let url = rig.controller.link(atDocumentPoint: there) { opened.append(url) }
            return true
        }
        let links = Self.links(rig)
        #expect(links.map(\.name) == texts.flatMap(Self.applesLinks))
        #if os(macOS)
            for (row, text) in zip(Self.elements(rig), texts) {
                #expect(Self.marks(row) == Self.marks(Self.textView(text)))
                let press = #selector((any NSAccessibilityProtocol).accessibilityPerformPress)
                #expect(!row.isAccessibilitySelectorAllowed(press))
                #expect(row.links.allSatisfy { $0.isAccessibilitySelectorAllowed(press) })
                // What else VoiceOver asks a text, which the row must answer to have its links pressed.
                #expect(row.accessibilityNumberOfCharacters() == text.length)
                for (link, place) in zip(row.links, row.linkPlaces) {
                    #expect(row.accessibilityFrame(for: place) == link.accessibilityFrame())
                    #expect(row.accessibilityStyleRange(for: place.location) == place)
                    #expect(row.accessibilityString(for: place) == link.accessibilityLabel())
                }
                for index in 0..<text.length {
                    let character = row.accessibilityRange(for: index)
                    #expect(character == (text.string as NSString).rangeOfComposedCharacterSequence(at: index))
                    // A space at the end of a line hangs over it.
                    let isSpace = row.accessibilityString(for: character) == " "
                    let area = row.accessibilityFrame().insetBy(dx: isSpace ? -10 : -1, dy: -1)
                    #expect(area.contains(row.accessibilityFrame(for: character)))
                    #expect(row.accessibilityFrame(for: character) != row.accessibilityFrame())
                }
            }
        #endif
        for link in links {
            link.press()
            let url = try #require(opened.last)
            // In every link, a point that shows it, by looking at each.
            let points = stride(from: link.frame.minY + 1, to: link.frame.maxY, by: 3).lazy.flatMap { y in
                stride(from: link.frame.minX + 1, to: link.frame.maxX, by: 2).lazy.map { CGPoint(x: $0, y: y) }
            }
            #expect(points.contains { rig.controller.link(atDocumentPoint: $0) == url })
            #expect(link.name.hasSuffix(url.absoluteString))
        }
        #expect(opened.count == links.count)
        #expect(rig.opened.isEmpty)

        // One that the app leaves opens.
        let takes = rig.view.onTapItem
        rig.view.onTapItem = { _, _ in false }
        for link in links { link.press() }
        #expect(rig.opened == opened)
        rig.view.onTapItem = takes

        // Changed, a row has the links of its new text once that is prepared, and none until then. A link that VoiceOver
        // may be on never becomes another.
        func show(_ texts: [NSAttributedString]) {
            rig.controller.setItems(
                [GatedItem(id: "top", height: 300)]
                    + texts.enumerated().map {
                        TextItem(id: "\($0)", styledText: StyledText(attributedString: $1, defaultFont: .system(size: 14)))
                    })
        }
        // Below the view, and in it, where rows are prepared at once.
        for top in [0, 300] as [CGFloat] {
            show(texts)
            #expect(await rig.settle() == nil)
            rig.scroll(to: top)
            #expect(await rig.settle() == nil)
            let old = Self.elements(rig).flatMap(\.links).map { ($0, Self.address(ofLink: $0)) }
            let changed = texts.map { _ in rng.pick(texts) }
            show(changed)
            for isPrepared in [false, true] {
                if isPrepared { _ = await rig.settle() }
                for (row, text) in zip(Self.elements(rig), changed) where isPrepared || !row.links.isEmpty {
                    #expect(row.links.map(Self.name(ofLink:)) == Self.applesLinks(text))
                    #if os(macOS)
                        #expect(Self.marks(row) == Self.marks(Self.textView(text)))
                    #endif
                }
                for (link, address) in old { #expect(Self.address(ofLink: link) == address) }
            }
        }
    }

    static func elementsForVoiceOver(_ rig: HostRig) -> [NSObject] {
        #if os(macOS)
            (rig.view.accessibilityChildren() ?? []).compactMap { $0 as? NSObject }
        #else
            (rig.view.contentView.accessibilityElements ?? []).compactMap { $0 as? NSObject }
        #endif
    }

    static func label(of element: NSObject) -> String {
        #if os(macOS)
            let element = element as? any NSAccessibilityProtocol
            return element?.accessibilityTitle() ?? element?.accessibilityValue() as? String ?? ""
        #else
            return element.accessibilityLabel ?? ""
        #endif
    }

    /// VoiceOver elements are reused by item ID, so nothing from an earlier role may be read out.
    @Test
    func accessibilityFollowsAnItemsRole() async {
        let roles: [DisplayAccessibilityDescriptor.Role] = [
            .disclosure(isExpanded: true), .staticText, .image, .heading(level: 2), .staticText,
            .disclosure(isExpanded: false), .heading(level: 3), .image,
        ]
        func item(_ step: Int) -> RoleItem {
            RoleItem(id: "a", descriptor: DisplayAccessibilityDescriptor(label: "step \(step)", role: roles[step]))
        }
        let rig = await Self.makeRig([item(0)])
        defer { rig.detach() }
        _ = Self.elements(rig)
        for step in roles.indices.dropFirst() {
            rig.controller.setItems([item(step)])
            _ = await rig.settle()
            let reused = Self.elements(rig).map(Self.spoken)
            let fresh = await Self.makeRig([item(step)])
            #expect(reused == Self.elements(fresh).map(Self.spoken))
            fresh.detach()
        }
    }

    #if os(macOS)
        /// VoiceOver keeps its place only while the element it is on exists. As in a table view it must, however the list
        /// scrolls and grows, and so must those beside it, so that it goes on from there. Their drawings must not.
        @Test(arguments: 0..<4 * scale)
        func voiceOverKeepsItsPlace(seed: Int) async throws {
            var rng = TestRNG(seed: UInt64(seed))
            func row(_ index: Int) -> ChatRow {
                ChatRow(id: "row \(index)", height: rng.pick([20, 45, 130, 300, 900]), buttons: rng.pick([0, 0, 1, 2]))
            }
            var rows = (0..<30).map(row)
            let rig = await Self.makeRig(rows)
            defer { rig.detach() }
            rig.view.overlayHost.isVoiceOverOn = { true }
            rig.view.overlayProvider = Buttons()
            rig.scroll(to: CGFloat(rng.int(in: 0..<3_000)))
            _ = await rig.settle()
            let shown = Self.elementsForVoiceOver(rig).filter {
                let frame = (($0 as? any NSAccessibilityProtocol)?.accessibilityFrame() ?? .null)
                return rig.window.contentRect(forFrameRect: rig.window.frame).intersects(frame)
            }
            let resting = rng.pick(shown)
            let label = Self.label(of: resting)
            for _ in 0..<12 {
                switch rng.int(in: 0..<6) {
                case 0:
                    rows.append(row(rows.count))
                    rig.controller.setItems(rows)
                case 3:
                    // Not its own, whose buttons may no longer be there.
                    let index = rng.int(in: 0..<rows.count)
                    guard !label.hasPrefix(rows[index].id) else { break }
                    rows[index] = row(index)
                    rig.controller.setItems(rows)
                case 4: rig.resize(to: CGSize(width: CGFloat(rng.int(in: 200..<400)), height: 300))
                case 1: rig.controller.jumpToEnd()
                case 2: rig.view.releaseOffscreenMemory()
                default: rig.scroll(to: CGFloat(rng.int(in: 0..<8_000)))
                }
                #expect(await rig.settle() == nil)
                let elements = Self.elementsForVoiceOver(rig)
                let labels = elements.map(Self.label)
                let place = try #require(elements.firstIndex { $0 === resting }, "it left \(label)")
                #expect(labels[place] == label)
                // Rows further away have their buttons once they are reached. None has those of an earlier version.
                let row = try #require(rows.firstIndex { ([$0.id] + $0.buttonIDs).contains(label) })
                let own = [rows[row].id] + rows[row].buttonIDs
                let top = try #require(labels.firstIndex(of: own[0]))
                #expect(labels[top...].prefix(own.count) == own[...])
                let ids = Set(rows.map(\.id))
                #expect(labels[..<top].last(where: ids.contains) == (row > 0 ? rows[row - 1].id : nil))
                #expect(labels[(top + own.count)...].first == (row + 1 < rows.count ? rows[row + 1].id : nil))
                #expect(Set(labels).isSubset(of: rows.flatMap { [$0.id] + $0.buttonIDs }))
                let kept = rig.visibleRect.insetBy(dx: 0, dy: -4 * rig.visibleRect.height)
                #expect(rig.bandFrames.allSatisfy(kept.intersects))
            }
            rig.view.overlayHost.isVoiceOverOn = { false }
            rig.scroll(to: 0)
            _ = await rig.settle()
            rig.scroll(to: 8_000)
            _ = await rig.settle()
            #expect(!Self.elementsForVoiceOver(rig).contains { Self.label(of: $0) == "row 0" })
        }

        /// Rows that stay for VoiceOver get other heights with another width. Nothing of them may cover those in view, and
        /// back in view each has its buttons where they belong.
        @Test(arguments: 0..<UInt64(3 * scale))
        func rowsKeptForVoiceOverCoverNoOthers(seed: UInt64) async {
            var rng = TestRNG(seed: seed)
            let rows = (0..<16).map { ChatRow(id: "row \($0)", height: rng.pick([60, 900, 1_500]), buttons: 2) }
            let rig = await Self.makeRig(rows)
            defer { rig.detach() }
            rig.view.overlayHost.isVoiceOverOn = { true }
            rig.view.overlayProvider = Buttons()
            let layout = { rig.controller.layout }
            var buttonsSeen = 0
            func check() {
                for (id, frame) in rig.shownItemFrames where frame.intersects(rig.visibleRect) {
                    #expect(rig.controller.itemIndex.index(for: id).map(layout().frame(forItemAt:)) == frame)
                }
                for case let button as NSButton in rig.view.subviews.flatMap(\.subviews) where button.frame.intersects(rig.visibleRect) {
                    let row = rows.firstIndex { $0.buttonIDs.contains(button.title) }
                    #expect(row.map { layout().frame(forItemAt: $0).maxY - 16 } == button.frame.minY, "\(button.title)")
                    buttonsSeen += 1
                }
            }
            for width in [220, 440, 220, CGFloat(rng.int(in: 200..<700))] {
                rig.resize(to: CGSize(width: width, height: 300))
                #expect(await rig.settle() == nil)
                check()
                let isDown = rng.chance(50)
                for step in 0...12 {
                    let part = CGFloat(isDown ? step : 12 - step) / 12
                    rig.scroll(to: (part * (layout().totalHeight - 300)).rounded())
                    #expect(await rig.settle() == nil)
                    check()
                }
                // Next to a button, where one of another row would show.
                let row = rng.int(in: 1..<rows.count)
                rig.scroll(to: max(0, layout().frame(forItemAt: row).maxY - 150).rounded())
                #expect(await rig.settle() == nil)
                check()
            }
            #expect(buttonsSeen > 0)
        }

        /// An app's label can say more than the text, and a client can ask for any range: only what is shown has a frame of its own.
        @Test func onlyShownCharactersHaveAFrame() async throws {
            let rig = await Self.makeRig([
                TextItem(id: "0", text: "hello world"),
                TextItem(id: "1", text: "hello world", accessibilityLabel: "Assistant: hello world"),
            ])
            defer { rig.detach() }
            let rows = Self.elements(rig)
            let (plain, labeled) = (try #require(rows.first), try #require(rows.last))
            let prefix = 11
            for location in 0..<30 {
                for length in 0..<30 {
                    let frame = labeled.accessibilityFrame(for: NSRange(location: location, length: length))
                    let shown = NSIntersectionRange(
                        NSRange(location: location, length: length), NSRange(location: prefix, length: 11))
                    let expected =
                        shown.length == 0
                        ? .zero : plain.accessibilityFrame(for: NSRange(location: shown.location - prefix, length: shown.length))
                    #expect(frame.width == expected.width && frame.minX == expected.minX, "\(location), \(length)")
                }
            }
            for index in [-1, 22, .max] {
                #expect(labeled.accessibilityRange(for: index).length == 0)
                #expect(labeled.accessibilityStyleRange(for: index).length == 0)
            }
            #expect(labeled.accessibilityFrame(for: NSRange(location: .max, length: 1)) == .zero)
        }

        static func elements(_ rig: HostRig) -> [DisplayAccessibilityElement] {
            (rig.view.accessibilityChildren() ?? []).compactMap { $0 as? DisplayAccessibilityElement }
        }

        static func spoken(_ element: DisplayAccessibilityElement) -> [String] {
            [element.accessibilityRole()?.rawValue, element.accessibilityLabel()].compactMap { $0 }
                + [element.accessibilityValue().map { "\($0)" } ?? ""]
        }

        /// The links of a text and their addresses, as Apple's text view gives them.
        static func applesLinks(_ text: NSAttributedString) -> [String] {
            (textView(text).accessibilityChildren() ?? []).compactMap { $0 as? any NSAccessibilityProtocol }
                .filter { $0.accessibilityRole() == .link }.map(name(ofLink:))
        }

        static func textView(_ text: NSAttributedString) -> NSTextView {
            let view = NSTextView(frame: CGRect(x: 0, y: 0, width: 200, height: 1_000))
            view.isEditable = false
            view.textStorage?.setAttributedString(text)
            return view
        }

        /// Where the links are in a text, by which VoiceOver opens the one it is on.
        static func marks(_ element: any NSAccessibilityProtocol) -> [NSRange] {
            let all = NSRange(location: 0, length: (element.accessibilityValue() as? String ?? "").utf16.count)
            var found: [NSRange] = []
            element.accessibilityAttributedString(for: all)?
                .enumerateAttribute(.accessibilityLink, in: all) { link, range, _ in
                    if link != nil { found.append(range) }
                }
            return found
        }

        /// Each link VoiceOver finds in the rows, where it is, and what a press on it does.
        static func links(_ rig: HostRig) -> [(name: String, frame: CGRect, press: () -> Void)] {
            elements(rig).flatMap(\.links).map { link in
                let frame = rig.view.convert(rig.window.convertFromScreen(link.accessibilityFrame()), from: nil)
                return (name(ofLink: link), frame, { _ = link.accessibilityPerformPress() })
            }
        }

        static func address(ofLink link: any NSAccessibilityProtocol) -> String {
            link.accessibilityURL()?.absoluteString ?? ""
        }

        static func name(ofLink link: any NSAccessibilityProtocol) -> String {
            "\(link.accessibilityLabel() ?? "") \(address(ofLink: link))"
        }
    #else
        /// It keeps the rows it was given, and would stop reading at the last of them.
        @Test
        func voiceOverIsToldOfOtherRows() async {
            let rig = await Self.makeRig((0..<200).map { TextItem(id: "r\($0)", text: "row \($0)") })
            defer { rig.detach() }
            let content = rig.view.contentView
            var told = 0
            content.onAccessibleElementsChange = { told += 1 }
            func scroll(to top: CGFloat) {
                rig.view.contentOffset.y = top
                rig.view.layoutIfNeeded()
            }
            func lastRow() -> String? { (content.accessibilityElements?.last as? DisplayAccessibilityRow)?.accessibilityLabel }
            scroll(to: 400)
            #expect(told == 0, "nobody has asked for rows")
            let last = lastRow()
            rig.controller.updateItems([(25, TextItem(id: "r25", text: "row 25, edited"))])
            _ = await rig.settle()
            #expect(told == 0, "the rows are the same")
            scroll(to: 1_600)
            #expect(told == 1)
            #expect(lastRow() != last)
        }

        /// It goes back to the row of a link that it is on but doesn't find.
        @Test
        func voiceOverFindsTheLinkThatItIsOn() async throws {
            let text = NSAttributedString(string: "link", attributes: [.link: "https://example.com"])
            let styled = StyledText(attributedString: text, defaultFont: .system(size: 14))
            func rows(_ range: Range<Int>) -> [TextItem] { range.map { TextItem(id: "r\($0)", styledText: styled) } }
            let rig = await Self.makeRig(rows(0..<4))
            defer { rig.detach() }
            func given() -> [DisplayAccessibilityRow] {
                (rig.view.contentView.accessibilityElements ?? []).compactMap { $0 as? DisplayAccessibilityRow }
            }
            func voiceOverMoves(to element: NSObject) {
                for info in [[:], [UIAccessibility.focusedElementUserInfoKey: element]] {
                    NotificationCenter.default.post(
                        name: UIAccessibility.elementFocusedNotification, object: nil, userInfo: info)
                }
            }
            let all = given()
            let links = all.compactMap(\.links.first)
            try #require(all.count == 4 && links.count == 4)
            voiceOverMoves(to: links[1])
            #expect(given() == [all[0], all[1], links[1], all[2], all[3]])
            rig.controller.setItems(rows(0..<5))
            _ = await rig.settle()
            #expect(given().count == 6 && given()[2] == links[1])
            #expect(Self.links(rig).count == 5, "the rotor finds each once")
            voiceOverMoves(to: links[2])
            #expect(given().firstIndex(of: links[2]) == 3 && !given().contains(links[1]))
            rig.controller.setItems(rows(3..<5))
            _ = await rig.settle()
            #expect(given().count == 2, "the link is gone")
            voiceOverMoves(to: links[3])
            voiceOverMoves(to: all[3])
            #expect(given().count == 2)
        }

        /// VoiceOver doesn't look inside an element.
        static func elements(_ rig: HostRig) -> [DisplayAccessibilityRow] {
            guard !rig.view.contentView.isAccessibilityElement else { return [] }
            rig.view.contentView.invalidateAccessibilityElements()
            return (rig.view.contentView.accessibilityElements ?? []).compactMap { $0 as? DisplayAccessibilityRow }
        }

        /// VoiceOver says it in the reader's language, as it does not with a value of ours.
        @Test
        func aDisclosureSaysWhetherItIsOpen() async {
            let rig = await Self.makeRig([true, false].map {
                RoleItem(id: "\($0)", descriptor: DisplayAccessibilityDescriptor(label: "Sources", role: .disclosure(isExpanded: $0)))
            })
            defer { rig.detach() }
            let rows = Self.elements(rig)
            #expect(rows.map(\.accessibilityExpandedStatus) == [.expanded, .collapsed])
            #expect(rows.allSatisfy { $0.accessibilityValue == nil })
        }

        static func spoken(_ element: DisplayAccessibilityRow) -> [String] {
            ["\(element.accessibilityTraits.rawValue) \(element.accessibilityExpandedStatus.rawValue)"]
                + [element.accessibilityLabel, element.accessibilityValue].compactMap { $0 }
        }

        /// The links of a text. Apple's text view has a rotor to compare with only while VoiceOver is on.
        static func applesLinks(_ text: NSAttributedString) -> [String] {
            var found: [String] = []
            text.enumerateAttribute(.link, in: NSRange(location: 0, length: text.length)) { link, range, _ in
                if let link = link as? URL { found.append("\((text.string as NSString).substring(with: range)) \(link)") }
            }
            return found
        }

        /// What VoiceOver gets to with the rotor for links, from the top until there is no other.
        static func rotorLinks(_ view: UIView) -> [NSObject] {
            guard let rotor = view.accessibilityCustomRotors?.first(where: { $0.systemRotorType == .link }) else { return [] }
            let search = UIAccessibilityCustomRotorSearchPredicate()
            search.searchDirection = .next
            var found: [NSObject] = []
            while let next = rotor.itemSearchBlock(search), let link = next.targetElement as? NSObject,
                !found.contains(link), found.count < 1_000
            {
                found.append(link)
                search.currentItem = next
            }
            return found
        }

        static func links(_ rig: HostRig) -> [(name: String, frame: CGRect, press: () -> Void)] {
            rotorLinks(rig.view.contentView).compactMap { $0 as? DisplayAccessibilityRow }.map { link in
                (name(ofLink: link), link.accessibilityFrameInContainerSpace, { _ = link.accessibilityActivate() })
            }
        }

        static func address(ofLink link: DisplayAccessibilityRow) -> String { link.url?.absoluteString ?? "" }

        static func name(ofLink link: DisplayAccessibilityRow) -> String {
            "\(link.accessibilityLabel ?? "") \(address(ofLink: link))"
        }

        /// Backward too, from any row or link, and a row that is only one link opens it.
        @Test
        func theLinkRotorGoesBothWays() async throws {
            let link = StyledText(
                attributedString: NSAttributedString(string: "go", attributes: [.link: "https://a.b"]),
                defaultFont: .system())
            let rig = await Self.makeRig([
                TextItem(id: "0", text: "none"), TextItem(id: "1", styledText: link), TextItem(id: "2", text: "none"),
                TextItem(id: "3", styledText: link),
            ])
            defer { rig.detach() }
            var tapped: [String] = []
            rig.view.onTapItem = { id, _ in
                tapped.append(id)
                return true
            }
            let rows = Self.elements(rig)
            let links = rows.flatMap(\.links)
            #expect(links.count == 2)
            let rotor = try #require(rig.view.contentView.accessibilityCustomRotors?.first)
            func go(_ direction: UIAccessibilityCustomRotor.Direction, from element: NSObject) -> NSObject? {
                let search = UIAccessibilityCustomRotorSearchPredicate()
                search.searchDirection = direction
                search.currentItem = UIAccessibilityCustomRotorItemResult(targetElement: element, targetRange: nil)
                return rotor.itemSearchBlock(search)?.targetElement as? NSObject
            }
            #expect(go(.next, from: rows[0]) === links[0] && go(.next, from: rows[1]) === links[0])
            #expect(go(.next, from: links[0]) === links[1] && go(.next, from: rows[2]) === links[1])
            #expect(go(.next, from: links[1]) == nil && go(.previous, from: links[0]) == nil)
            #expect(go(.previous, from: links[1]) === links[0] && go(.previous, from: rows[3]) === links[0])
            #expect(!rows[0].accessibilityActivate() && rows[1].accessibilityActivate() && tapped == ["1"])
            // From something inside a button, which isn't listed, and to a link of the app's own.
            let (button, inside) = (UIView(), UIView())
            button.frame = rig.controller.layout.frame(forItemAt: 2)
            inside.frame = button.bounds
            button.addSubview(inside)
            rig.view.contentView.overlaysView?.addSubview(button)
            _ = Self.elements(rig)
            #expect(go(.next, from: inside) === links[1] && go(.previous, from: inside) === links[0])
            button.accessibilityTraits = .link
            #expect(go(.next, from: links[0]) === button)
            rig.controller.setItems([TextItem(id: "0", text: "none")])
            _ = await rig.settle()
            _ = Self.elements(rig)
            #expect(rig.view.contentView.accessibilityCustomRotors == nil)
        }
    #endif
}

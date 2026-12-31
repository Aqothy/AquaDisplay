import AquaDisplay
import AquaText
import CoreText
import Foundation

/// A long document, the same on every run: headings, paragraphs, quotes, lists, and code.
final class Markdown: Sendable {
    enum Kind: CaseIterable { case heading, paragraph, quote, list, code }

    let blocks: [(kind: Kind, bytes: Range<Int>)]
    private let source: [UInt8]

    init(bytes: Int) {
        let words = [
            "the", "a", "list", "of", "rows", "keeps", "its", "place", "while", "text", "arrives", "above", "and", "below",
            "each", "frame", "*only*", "draws", "**what changed**", "`layout`", "before", "scrolling", "`viewportTop`",
            "stays", "within", "one", "screen", "measured", "again", "when", "**width**", "changes,", "so", "nothing", "moves.",
        ]
        let lines = [
            "let height = rows.reduce(0) { $0 + $1.height }", "guard height > 0 else { return nil }",
            "for index in 0..<count where !isReady[index] {", "    measure(index, width: 640.5) // on another thread",
            "}", "return \"\\(height) points\"", "", "if let cached = cache[key] { return cached }",
        ]
        var random: UInt64 = 1
        func pick(_ count: Int) -> Int {
            random = random &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Int((random >> 33) % UInt64(count))
        }
        func sentence(_ count: Int) -> String { (0..<count).map { _ in words[pick(words.count)] }.joined(separator: " ") }
        var (source, blocks): ([UInt8], [(Kind, Range<Int>)]) = ([], [])
        source.reserveCapacity(bytes + 4_096)
        while source.count < bytes {
            let kind = blocks.count.isMultiple(of: 5) ? .heading : Kind.allCases[1 + pick(4)]
            let start = source.count
            switch kind {
            case .heading: source += "Part \(blocks.count) \(sentence(3))".utf8
            case .paragraph: source += sentence(20 + pick(80)).utf8
            case .quote: source += sentence(10 + pick(20)).utf8
            case .list: source += (1...3).map { "\($0). \(sentence(8))" }.joined(separator: "\n").utf8
            case .code: source += (0..<(3 + pick(20))).map { _ in lines[pick(lines.count)] }.joined(separator: "\n").utf8
            }
            blocks.append((kind, start..<source.count))
        }
        (self.source, self.blocks) = (source, blocks)
    }

    func text(_ index: Int) -> StyledText {
        let (kind, bytes) = blocks[index]
        let raw = String(decoding: source[bytes], as: UTF8.self)
        return kind == .code ? Self.highlighted(raw) : Self.styled(raw, kind == .heading ? Self.heading : Self.body)
    }

    private static let heading = TextFont(font: system(18, .traitBold))
    private static let body = TextFont(font: system(13))
    private static let bold = TextFont(font: system(13, .traitBold))
    private static let italic = TextFont(font: system(13, .traitItalic))
    private static let mono = TextFont.monospaced(size: 12)
    private static let plain = TextRunStyle(color: .rgba(red: 0.8, green: 0.8, blue: 0.8, alpha: 1))
    private static let strong = TextRunStyle(color: .rgba(red: 1, green: 1, blue: 1, alpha: 1))
    private static let keyword = TextRunStyle(color: .rgba(red: 1, green: 0.4, blue: 0.6, alpha: 1))
    private static let name = TextRunStyle(color: .rgba(red: 0.4, green: 0.8, blue: 1, alpha: 1))
    private static let code = TextRunStyle(
        color: .rgba(red: 0.5, green: 0.8, blue: 1, alpha: 1), backgroundColor: .rgba(red: 1, green: 1, blue: 1, alpha: 0.1))

    private static func system(_ size: CGFloat, _ traits: CTFontSymbolicTraits = []) -> CTFont {
        let font = CTFontCreateUIFontForLanguage(.system, size, nil) ?? CTFontCreateWithName("Helvetica" as CFString, size, nil)
        return CTFontCreateCopyWithSymbolicTraits(font, 0, nil, traits, traits) ?? font
    }

    /// `**bold**`, `*italic*`, and `` `code` ``: each mark ends the part before it and starts another.
    private static func styled(_ raw: String, _ font: TextFont) -> StyledText {
        var text = StyledText()
        for (index, part) in raw.split(separator: "`", omittingEmptySubsequences: false).enumerated() {
            guard index.isMultiple(of: 2) else { text.append(String(part), font: mono, style: code); continue }
            for (index, part) in part.split(separator: "**", omittingEmptySubsequences: false).enumerated() {
                guard index.isMultiple(of: 2) else { text.append(String(part), font: bold, style: strong); continue }
                for (index, part) in part.split(separator: "*", omittingEmptySubsequences: false).enumerated() {
                    text.append(String(part), font: index.isMultiple(of: 2) ? font : italic, style: plain)
                }
            }
        }
        return text
    }

    private static func highlighted(_ raw: String) -> StyledText {
        var text = StyledText()
        var rest = raw[...]
        while let first = rest.first {
            let isWord = first.isLetter
            let end = rest.firstIndex { $0.isLetter != isWord } ?? rest.endIndex
            let style = !isWord ? plain : ["let", "guard", "else", "return", "for", "in", "where", "if"].contains(rest[..<end]) ? keyword : name
            text.append(String(rest[..<end]), font: mono, style: style)
            rest = rest[end...]
        }
        return text
    }
}

/// Many blocks as one item, which becomes those blocks when it comes near the view.
struct MarkdownSection: ExpandableDisplayItem, SelectableDisplayItem {
    let markdown: Markdown
    let blocks: Range<Int>

    var id: String { "section \(blocks.lowerBound)" }

    static func all(of markdown: Markdown) -> [MarkdownSection] {
        stride(from: 0, to: markdown.blocks.count, by: 32).map {
            MarkdownSection(markdown: markdown, blocks: $0..<min($0 + 32, markdown.blocks.count))
        }
    }

    func isContentEqual(to other: any DisplayItem) -> Bool {
        guard let other = other as? MarkdownSection else { return false }
        return other.markdown === markdown && other.blocks == blocks
    }

    func expand(context: DisplayContext) -> [any DisplayItem] {
        blocks.map { MarkdownBlock(markdown: markdown, index: $0, groupID: id) }
    }

    func estimatedSize(for constraint: DisplaySizeConstraint, context: DisplayContext) -> CGSize {
        let height = blocks.reduce(0) {
            $0 + MarkdownBlock(markdown: markdown, index: $1, groupID: "").estimatedSize(for: constraint, context: context).height
        }
        return CGSize(width: constraint.width, height: height)
    }

    /// Never shown, as its blocks take its place first.
    func prepare(
        for constraint: DisplaySizeConstraint, context: DisplayContext, previous: DisplayPreviousPrepared?
    ) -> any DisplayPreparedItem {
        TextItem(id: id, text: "").prepare(for: constraint, context: context, previous: nil)
    }

    func selectableUTF16Length(context: DisplayContext) -> Int? { selectableText(context: context)?.utf16.count }
    func selectableText(context: DisplayContext) -> String? {
        blocks.map { markdown.text($0).text }.joined(separator: "\n")
    }
}

struct MarkdownBlock: SelectableDisplayItem, AccessibleDisplayItem {
    let markdown: Markdown
    let index: Int
    let groupID: String

    var id: String { String(index) }

    func isContentEqual(to other: any DisplayItem) -> Bool {
        guard let other = other as? MarkdownBlock else { return false }
        return other.markdown === markdown && other.index == index
    }

    func estimatedSize(for constraint: DisplaySizeConstraint, context: DisplayContext) -> CGSize {
        let (kind, bytes) = markdown.blocks[index]
        let lines = kind == .code ? CGFloat(bytes.count) / 32 : CGFloat(bytes.count) * 6.4 / max(1, constraint.width - 68)
        return CGSize(width: constraint.width, height: 14 + 16 * lines.rounded(.up))
    }

    func prepare(
        for constraint: DisplaySizeConstraint, context: DisplayContext, previous: DisplayPreviousPrepared?
    ) -> any DisplayPreparedItem {
        // A new width needs no text, as it is taken from the last layout.
        let text = if case .resized = previous { StyledText() } else { markdown.text(index) }
        let isBoxed = [.code, .quote].contains(markdown.blocks[index].kind)
        var item = TextItem(
            id: id, styledText: text, insets: DisplayEdgeInsets(top: 6, leading: 34, bottom: 8, trailing: 34))
        if isBoxed {
            item.backgroundColor = .rgba(red: 0.1, green: 0.1, blue: 0.12, alpha: 1)
            item.cornerRadius = 10
        }
        return item.prepare(for: constraint, context: context, previous: previous)
    }

    func selectableUTF16Length(context: DisplayContext) -> Int? { markdown.text(index).length }
    func selectableText(context: DisplayContext) -> String? { markdown.text(index).text }
    func accessibilityDescriptor(context: DisplayContext) -> DisplayAccessibilityDescriptor? {
        DisplayAccessibilityDescriptor(label: markdown.text(index).text)
    }
}

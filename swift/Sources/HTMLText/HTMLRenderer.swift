/// Writes a parsed document as plain text, laid out as the TypeScript server's html-to-text does
/// with the options that server gives it.
struct HTMLRenderer {
    private let document: HTMLDocument
    private var blocks = [TextBlock()]
    private var transforms: [WordTransform] = []
    private var budget = LayoutBudget()

    /// Elements nested deeper than this are read as plain inline text. Real mail nests tables a few
    /// dozen deep; the limit keeps a hostile message from exhausting the stack.
    static let deepest = 100

    private enum WordTransform {
        case uppercase
        /// Collects the words of a link, to compare with its address.
        case capture(Units)
    }

    init(document: HTMLDocument) {
        self.document = document
    }

    /// The text of the body, or of everything when there is no body.
    mutating func render() -> Units {
        let bodies = document.outermost(from: HTMLDocument.root) { [document] in
            document.visibleElementName($0) == "body"
        } descend: { [document] in
            document.visibleElementName($0) != nil
        }
        for node in bodies.isEmpty ? Array(document.children(of: HTMLDocument.root)) : bodies {
            visit(node, depth: 0)
        }
        return blocks[0].text
    }

    // MARK: Nodes

    private mutating func visitChildren(of node: HTMLDocument.NodeID, depth: Int) {
        for child in document.children(of: node) { visit(child, depth: depth + 1) }
    }

    private mutating func visit(_ node: HTMLDocument.NodeID, depth: Int) {
        switch document.nodes[node].content {
        case .text(let text): addInline(text)
        case .element(let name, let attributes):
            if depth >= Self.deepest {
                addFlattened(node)
            } else {
                visitElement(node, name: name, attributes: attributes, depth: depth)
            }
        case .root, .markup: break
        }
    }

    private mutating func visitElement(
        _ node: HTMLDocument.NodeID, name: String, attributes: HTMLDocument.Attributes, depth: Int
    ) {
        switch name {
        case "script", "style", "img": break
        case "br": blocks[blocks.count - 1].addLineBreak()
        case "wbr": blocks[blocks.count - 1].allowWordBreak()
        case "a": renderLink(node, address: attributes.href, depth: depth)
        case "article", "aside", "div", "footer", "form", "header", "main", "nav", "section":
            renderBlock(node, before: 1, after: 1, depth: depth)
        case "p": renderBlock(node, before: 2, after: 2, depth: depth)
        case "pre": renderBlock(node, before: 2, after: 2, isPreformatted: true, depth: depth)
        case "h1", "h2", "h3": renderBlock(node, before: 3, after: 2, depth: depth)
        case "h4", "h5", "h6":
            transforms.append(.uppercase)
            renderBlock(node, before: 2, after: 2, depth: depth)
            transforms.removeLast()
        case "hr":
            openBlock(before: 2)
            addInline(Units(repeating: .hyphen, count: 40))
            closeBlock(after: 2)
        case "blockquote": renderQuote(node, depth: depth)
        case "ul": renderList(node, depth: depth) { Units(" * ".utf16) }
        case "ol":
            var marker = ListMarker(attributes: attributes)
            renderList(node, depth: depth) { marker.next() }
        case "table": renderTable(node, depth: depth)
        default: visitChildren(of: node, depth: depth)
        }
    }

    /// The text inside `node` with no layout, a space between its parts.
    private mutating func addFlattened(_ node: HTMLDocument.NodeID) {
        let texts = document.outermost(from: node) { [document] in
            if case .text = document.nodes[$0].content { true } else { false }
        } descend: { [document] in
            document.visibleElementName($0) != nil
        }
        for text in texts {
            guard case .text(let units) = document.nodes[text].content else { continue }
            addInline(units)
            addInline([.space])
        }
    }

    // MARK: Inline text

    private mutating func addInline(_ text: Units, transformed: Bool = true) {
        guard transformed, !transforms.isEmpty else {
            blocks[blocks.count - 1].addInline(text) { Units($0) }
            return
        }
        var transforms = exchange(&self.transforms, with: [])
        defer { self.transforms = transforms }
        blocks[blocks.count - 1].addInline(text) { slice in
            var word = Units(slice)
            // Innermost first, so a link in a heading compares its words before they change.
            for index in transforms.indices.reversed() {
                switch transforms[index] {
                case .uppercase: word = Units(String(decoding: word, as: UTF16.self).uppercased().utf16)
                case .capture(var words):
                    transforms[index] = .uppercase
                    words += word
                    transforms[index] = .capture(words)
                }
            }
            return word
        }
    }

    private mutating func renderLink(_ node: HTMLDocument.NodeID, address: Units?, depth: Int) {
        var address = address ?? []
        // Case-sensitive, unlike tag names.
        if address.starts(with: "mailto:".utf16) { address.removeFirst(7) }
        guard let first = address.first, first != .hash else {
            visitChildren(of: node, depth: depth)
            return
        }
        transforms.append(.capture([]))
        visitChildren(of: node, depth: depth)
        guard case .capture(let words) = transforms.removeLast(), words != address else { return }
        addInline(
            words.isEmpty ? address : Units(" [".utf16) + address + Units("]".utf16), transformed: false)
    }

    // MARK: Blocks

    private mutating func openBlock(before: Int, reserving reserved: Int = 0, isPreformatted: Bool = false) {
        let parent = blocks[blocks.count - 1]
        blocks.append(
            TextBlock(
                leadingBreaks: before,
                isPreformatted: isPreformatted || parent.isPreformatted,
                width: parent.width(reserving: reserved)
            )
        )
    }

    private mutating func closeBlock(after: Int) {
        let block = blocks.removeLast()
        add(block.text, of: block, after: after)
    }

    /// Adds what became of a finished block's text to the block around it.
    private mutating func add(_ text: Units, of block: TextBlock, after: Int) {
        blocks[blocks.count - 1].addBlock(
            text, before: block.leadingBreaks, after: max(block.owedBreaks, after))
    }

    private mutating func renderBlock(
        _ node: HTMLDocument.NodeID, before: Int, after: Int, isPreformatted: Bool = false, depth: Int
    ) {
        openBlock(before: before, isPreformatted: isPreformatted)
        visitChildren(of: node, depth: depth)
        closeBlock(after: after)
    }

    private mutating func renderQuote(_ node: HTMLDocument.NodeID, depth: Int) {
        openBlock(before: 2, reserving: 2)
        visitChildren(of: node, depth: depth)
        let quote = blocks.removeLast()
        let mark = Units("> ".utf16)
        add(
            mark + budget.indenting(quote.text.trimmingNewlines(), with: mark), of: quote, after: 2)
    }

    // MARK: Lists

    private mutating func renderList(
        _ node: HTMLDocument.NodeID, depth: Int, marker: () -> Units
    ) {
        let isNested = document.nodes[node].parent.flatMap(document.visibleElementName) == "li"
        var items: [(node: HTMLDocument.NodeID, marker: Units)] = []
        for child in document.children(of: node) {
            if case .text(let text) = document.nodes[child].content, text.allSatisfy(\.isScriptSpace) {
                continue
            }
            guard document.visibleElementName(child) == "li" else {
                items.append((child, []))
                continue
            }
            let next = marker()
            items.append((child, isNested ? Units(next.drop { $0.isScriptSpace }) : next))
        }
        guard !items.isEmpty else { return }
        let markerWidth = items.reduce(0) { max($0, $1.marker.count) }
        let spacing = isNested ? 1 : 2

        openBlock(before: spacing)
        for item in items {
            openBlock(before: 1, reserving: markerWidth)
            visit(item.node, depth: depth + 1)
            let block = blocks.removeLast()
            let indent = Units(repeating: .space, count: markerWidth)
            let text =
                item.marker + indent.dropFirst(item.marker.count)
                + budget.indenting(block.text[...], with: indent)
            add(text, of: block, after: 1)
        }
        let list = blocks.removeLast()
        let text = list.text
        if !text.isEmpty {
            blocks[blocks.count - 1].addBlock(text, before: list.leadingBreaks, after: spacing)
        }
    }

    // MARK: Tables

    private static let widestCell = 60

    private mutating func renderTable(_ node: HTMLDocument.NodeID, depth: Int) {
        let rows = document.outermost(from: node) { [document] in
            document.visibleElementName($0) == "tr"
        } descend: { [document] in
            ["thead", "tbody", "tfoot", "center"].contains(document.visibleElementName($0))
        }
        var table = TextTable()
        for row in rows {
            var cells: [TextTable.Cell] = []
            for child in document.children(of: row) {
                guard case .element(let name, let attributes) = document.nodes[child].content,
                    name == "td" || name == "th"
                else { continue }
                if name == "th" { transforms.append(.uppercase) }
                blocks.append(
                    TextBlock(
                        isPreformatted: blocks[blocks.count - 1].isPreformatted, width: Self.widestCell))
                visitChildren(of: child, depth: depth + 2)
                let text = blocks.removeLast().text
                if name == "th" { transforms.removeLast() }
                cells.append(
                    TextTable.Cell(
                        text: Units(text.trimmingNewlines()),
                        columns: Self.span(attributes.colspan), rows: Self.span(attributes.rowspan)))
            }
            table.rows.append(cells)
        }
        let text = table.render(budget: &budget)
        if !text.isEmpty { blocks[blocks.count - 1].addBlock(text, before: 2, after: 2) }
    }

    /// How many columns or rows a cell covers. Anything that isn't a positive number is 1, and
    /// HTML's own limit of 1,000 columns applies to both.
    private static func span(_ value: Units?) -> Int {
        guard let number = value.flatMap(ListMarker.integer), number >= 1 else { return 1 }
        return min(number, 1000)
    }
}

/// Numbers the items of an `<ol>`.
struct ListMarker {
    private var number: Int
    private let style: String

    init(attributes: HTMLDocument.Attributes) {
        number = attributes.start.flatMap(Self.integer) ?? 1
        style = attributes.type.map { String(decoding: $0, as: UTF16.self) } ?? "1"
    }

    /// A whole number small enough to count on from, or nil.
    static func integer(_ units: Units) -> Int? {
        let trimmed = String(decoding: units.drop { $0.isScriptSpace }, as: UTF16.self)
            .split(whereSeparator: \.isWhitespace)
        guard trimmed.count == 1, let number = Int32(trimmed[0]) else { return nil }
        return Int(number)
    }

    mutating func next() -> Units {
        defer { number += 1 }
        return Units(" \(label). ".utf16)
    }

    private var label: String {
        guard number > 0 else { return "\(number)" }
        switch style {
        case "a": return letters
        case "A": return letters.uppercased()
        case "i" where number < 4000: return roman.lowercased()
        case "I" where number < 4000: return roman
        default: return "\(number)"
        }
    }

    /// a to z, then aa, ab and so on.
    private var letters: String {
        var rest = number
        var result = ""
        while rest > 0 {
            rest -= 1
            result = String(UnicodeScalar(UInt8(0x61 + rest % 26))) + result
            rest /= 26
        }
        return result
    }

    private var roman: String {
        let numerals = [
            (1000, "M"), (900, "CM"), (500, "D"), (400, "CD"), (100, "C"), (90, "XC"), (50, "L"),
            (40, "XL"), (10, "X"), (9, "IX"), (5, "V"), (4, "IV"), (1, "I"),
        ]
        var rest = number
        var result = ""
        for (value, numeral) in numerals {
            while rest >= value {
                result += numeral
                rest -= value
            }
        }
        return result
    }
}

/// A forgiving HTML parser that reads broken mail markup the way the TypeScript server's parser
/// (htmlparser2) does, so both servers see the same document. It is not an HTML5 tree builder: it
/// closes elements that a new one implies, and otherwise trusts the tags it is given.
struct HTMLParser {
    static func parse(_ source: Units) -> HTMLDocument {
        var parser = HTMLParser(source: source)
        parser.run()
        return parser.document
    }

    private let source: Units
    private var index = 0
    private var document = HTMLDocument()

    private struct OpenElement {
        let name: String
        let node: HTMLDocument.NodeID
    }

    private var open: [OpenElement] = []
    /// How many of each name are open, so a stray end tag doesn't search the whole stack.
    private var openCounts: [String: Int] = [:]
    /// Whether each enclosing SVG or MathML context lets elements close themselves.
    private var foreignContexts = [false]
    /// The text node that following text is added to.
    private var currentText: HTMLDocument.NodeID?

    private init(source: Units) {
        self.source = source
    }

    // MARK: Text

    private mutating func run() {
        var textStart = 0
        while index < source.count {
            switch source[index] {
            case .ampersand:
                if let entity = HTMLEntity.read(source, at: index, inAttribute: false) {
                    addText(source[textStart..<index])
                    addText(entity.text)
                    index = entity.end
                    textStart = index
                } else {
                    index += 1
                }
            case .lessThan:
                let tagStart = index
                guard let end = endOfNonMarkup(from: tagStart) else {
                    addText(source[textStart..<tagStart])
                    readMarkup()
                    textStart = index
                    continue
                }
                index = end
            default:
                index += 1
            }
        }
        if textStart < source.count { addText(source[textStart...]) }
    }

    /// Where text goes on after a `<` that starts no markup, or nil when it does start some.
    private func endOfNonMarkup(from start: Int) -> Int? {
        guard start + 1 < source.count else { return source.count }
        let next = source[start + 1]
        if next == .exclamation || next == .question || next.isASCIILetter { return nil }
        guard next == .slash else { return start + 1 }
        var name = start + 2
        while name < source.count, source[name].isTagSpace { name += 1 }
        if name == source.count { return name }
        return source[name] == .greaterThan ? name + 1 : nil
    }

    private mutating func addText(_ text: some Collection<UInt16>) {
        guard !text.isEmpty else { return }
        if let currentText {
            document.appendText(text, to: currentText)
        } else {
            currentText = document.append(.text(Units(text)), to: currentParent)
        }
    }

    private var currentParent: HTMLDocument.NodeID { open.last?.node ?? HTMLDocument.root }

    // MARK: Markup

    /// Reads the tag, comment or declaration at `index` and moves past it.
    private mutating func readMarkup() {
        switch source[index + 1] {
        case .exclamation: readDeclaration()
        case .question: skipMarkup(contentStart: index + 2, searchFrom: index + 2)
        case .slash: readEndTag()
        default: readStartTag()
        }
    }

    private mutating func readDeclaration() {
        let start = index + 2
        if source.matches("--", at: start) {
            // The opening hyphens count towards the end, so `<!-->` is a whole comment.
            readComment(until: "-->", from: start)
        } else if source.matches("[cdata[", at: start), source[start + 1] == 0x43 {
            readComment(until: "]]>", from: start + 7)
        } else {
            // The character after `<!`, and one after a single hyphen, can't end the declaration.
            let hasHyphen = start < source.count && source[start] == .hyphen
            skipMarkup(contentStart: start, searchFrom: start + (hasHyphen ? 2 : 1))
        }
    }

    private mutating func readComment(until end: StaticString, from start: Int) {
        addMarkupNode()
        index = start
        while index < source.count, !source.matches(end, at: index) { index += 1 }
        index = min(index + end.utf8CodeUnitCount, source.count)
    }

    /// Skips to the next `>`. Without one the rest is text, as nothing was opened.
    private mutating func skipMarkup(contentStart: Int, searchFrom: Int) {
        if let end = source.firstIndex(of: .greaterThan, from: searchFrom) {
            addMarkupNode()
            index = end + 1
        } else {
            if contentStart < source.count { addText(source[contentStart...]) }
            index = source.count
        }
    }

    private mutating func addMarkupNode() {
        _ = document.append(.markup, to: currentParent)
        currentText = nil
    }

    private mutating func readEndTag() {
        var nameStart = index + 2
        while source[nameStart].isTagSpace { nameStart += 1 }
        guard source[nameStart].isASCIILetter else {
            skipMarkup(contentStart: nameStart, searchFrom: nameStart)
            return
        }
        var nameEnd = nameStart
        while nameEnd < source.count, source[nameEnd] != .greaterThan, !source[nameEnd].isTagSpace {
            nameEnd += 1
        }
        finishEndTag(name: nameStart..<nameEnd)
    }

    private mutating func finishEndTag(name: Range<Int>) {
        guard name.upperBound < source.count else {
            index = source.count
            return
        }
        closeElement(named: lowercasedString(name))
        index = source.firstIndex(of: .greaterThan, from: name.upperBound).map { $0 + 1 } ?? source.count
    }

    private mutating func readStartTag() {
        let nameStart = index + 1
        index = nameStart
        while index < source.count, !endsName(source[index]) { index += 1 }
        let name = lowercasedString(nameStart..<index)

        var attributes = HTMLDocument.Attributes()
        guard let isSelfClosing = readAttributes(into: &attributes) else {
            // The input ended inside the tag, so there is nothing to show for it.
            index = source.count
            return
        }
        openElement(named: name, attributes: attributes)
        if isSelfClosing {
            if foreignContexts.last == true, open.last?.name == name { popElement() }
        } else if let raw = RawTextElement(rawValue: name) {
            readRawText(raw)
        }
    }

    private func endsName(_ unit: UInt16) -> Bool {
        unit == .slash || unit == .greaterThan || unit.isTagSpace
    }

    /// Reads up to and including the `>`. Returns whether the tag closes itself, or nil when the
    /// input ends first.
    private mutating func readAttributes(into attributes: inout HTMLDocument.Attributes) -> Bool? {
        while true {
            var sawSlash = false
            while index < source.count, source[index].isTagSpace || source[index] == .slash {
                sawSlash = source[index] == .slash || sawSlash
                index += 1
            }
            guard index < source.count else { return nil }
            if source[index] == .greaterThan {
                index += 1
                return sawSlash
            }

            let nameStart = index
            index += 1
            while index < source.count, source[index] != .equals, !endsName(source[index]) { index += 1 }
            let name = nameStart..<index
            while index < source.count, source[index].isTagSpace { index += 1 }
            var value = Units()
            if index < source.count, source[index] == .equals {
                index += 1
                guard let read = readAttributeValue() else { return nil }
                value = read
            }
            store(value, for: name, in: &attributes)
        }
    }

    private mutating func readAttributeValue() -> Units? {
        while index < source.count, source[index].isTagSpace { index += 1 }
        guard index < source.count else { return nil }
        let quote = source[index]
        let isQuoted = quote == .doubleQuote || quote == .singleQuote
        if isQuoted { index += 1 }
        var value = Units()
        while index < source.count {
            let unit = source[index]
            if isQuoted ? unit == quote : (unit == .greaterThan || unit.isTagSpace) {
                if isQuoted { index += 1 }
                return value
            }
            if unit == .ampersand, let entity = HTMLEntity.read(source, at: index, inAttribute: true) {
                value.append(contentsOf: entity.text)
                index = entity.end
            } else {
                value.append(unit)
                index += 1
            }
        }
        return nil
    }

    /// Keeps the first value of each attribute, as browsers do.
    private func store(_ value: Units, for name: Range<Int>, in attributes: inout HTMLDocument.Attributes) {
        guard name.count <= 7 else { return }
        let key: WritableKeyPath<HTMLDocument.Attributes, Units?>
        switch lowercasedString(name) {
        case "href": key = \.href
        case "start": key = \.start
        case "type": key = \.type
        case "colspan": key = \.colspan
        case "rowspan": key = \.rowspan
        default: return
        }
        if attributes[keyPath: key] == nil { attributes[keyPath: key] = value }
    }

    private func lowercasedString(_ range: Range<Int>) -> String {
        String(decoding: source[range].lazy.map(\.asciiLowercased), as: UTF16.self)
    }

    // MARK: Raw text

    /// Elements whose content is text up to their own end tag, whatever it looks like.
    private enum RawTextElement: String {
        case script, style, title, textarea, xmp

        var endTag: StaticString {
            switch self {
            case .script: "</script"
            case .style: "</style"
            case .title: "</title"
            case .textarea: "</textarea"
            case .xmp: "</xmp"
            }
        }
    }

    private mutating func readRawText(_ element: RawTextElement) {
        let endTag = element.endTag
        var textStart = index
        while index < source.count {
            if source[index] == .lessThan, source.matches(endTag, at: index) {
                let nameEnd = index + endTag.utf8CodeUnitCount
                if nameEnd < source.count, source[nameEnd] == .greaterThan || source[nameEnd].isTagSpace {
                    addText(source[textStart..<index])
                    finishEndTag(name: (index + 2)..<nameEnd)
                    return
                }
            } else if element == .title, source[index] == .ampersand,
                let entity = HTMLEntity.read(source, at: index, inAttribute: false)
            {
                addText(source[textStart..<index])
                addText(entity.text)
                index = entity.end
                textStart = index
                continue
            }
            index += 1
        }
        addText(source[textStart...])
    }

    // MARK: Elements

    private mutating func openElement(named name: String, attributes: HTMLDocument.Attributes) {
        if let closes = HTMLRules.impliedEnds[name] {
            while let last = open.last, closes.contains(last.name) { popElement() }
        }
        let node = document.append(.element(name: name, attributes: attributes), to: currentParent)
        currentText = nil
        guard !HTMLRules.void.contains(name) else { return }
        open.append(OpenElement(name: name, node: node))
        openCounts[name, default: 0] += 1
        if HTMLRules.foreign.contains(name) {
            foreignContexts.append(true)
        } else if HTMLRules.htmlInsideForeign.contains(name) {
            foreignContexts.append(false)
        }
    }

    private mutating func closeElement(named name: String) {
        if HTMLRules.foreign.contains(name) || HTMLRules.htmlInsideForeign.contains(name) {
            _ = foreignContexts.popLast()
        }
        if HTMLRules.void.contains(name) {
            if name == "br" { openElement(named: name, attributes: .init()) }
        } else if openCounts[name, default: 0] > 0 {
            while let last = open.last {
                popElement()
                if last.name == name { break }
            }
        } else if name == "p" {
            openElement(named: name, attributes: .init())
            popElement()
        }
    }

    private mutating func popElement() {
        guard let element = open.popLast() else { return }
        openCounts[element.name, default: 1] -= 1
        currentText = nil
    }
}

/// What HTML says about elements, as far as reading mail needs it.
private enum HTMLRules {
    static let void: Set<String> = [
        "area", "base", "basefont", "br", "col", "command", "embed", "frame", "hr", "img", "input",
        "isindex", "keygen", "link", "meta", "param", "source", "track", "wbr",
    ]

    static let foreign: Set<String> = ["math", "svg"]

    static let htmlInsideForeign: Set<String> = [
        "mi", "mo", "mn", "ms", "mtext", "annotation-xml", "foreignobject", "desc", "title",
    ]

    /// The open elements that a new element of each name ends.
    static let impliedEnds: [String: Set<String>] = {
        let form: Set<String> = ["input", "option", "optgroup", "select", "button", "datalist", "textarea"]
        var ends: [String: Set<String>] = [
            "tr": ["tr", "th", "td"],
            "th": ["th"],
            "td": ["thead", "th", "td"],
            "body": ["head", "link", "script"],
            "li": ["li"],
            "option": ["option"],
            "optgroup": ["optgroup", "option"],
            "dd": ["dd", "dt"],
            "dt": ["dd", "dt"],
            "rt": ["rt", "rp"],
            "rp": ["rt", "rp"],
            "tbody": ["thead", "tbody"],
            "tfoot": ["thead", "tbody"],
        ]
        for name in ["select", "input", "output", "button", "datalist", "textarea"] { ends[name] = form }
        for name in [
            "p", "h1", "h2", "h3", "h4", "h5", "h6", "address", "article", "aside", "blockquote",
            "details", "div", "dl", "fieldset", "figcaption", "figure", "footer", "form", "header",
            "hr", "main", "nav", "ol", "pre", "section", "table", "ul",
        ] { ends[name] = ["p"] }
        return ends
    }()
}

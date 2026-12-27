/// The text of one block while it is being built: finished text, then the lines being filled.
struct TextBlock {
    /// The line breaks wanted between this block and the text before it.
    var leadingBreaks: Int
    /// The line breaks owed before the next text in this block.
    var owedBreaks = 0
    /// Whether whitespace is kept as it is, as in `<pre>`.
    let isPreformatted: Bool
    /// The longest line, in UTF-16 units, or nil for no wrapping.
    let width: Int?

    private var finished = Units()
    private var line = Units()
    private var lastWordStart = 0
    private var owesSpace = false
    private var mayBreakWord = false

    init(leadingBreaks: Int = 1, isPreformatted: Bool = false, width: Int? = nil) {
        self.leadingBreaks = leadingBreaks
        self.isPreformatted = isPreformatted
        self.width = width
    }

    /// The width left for text after `reserved` units of markup on every line.
    func width(reserving reserved: Int) -> Int? {
        width.map { max(20, $0 - reserved) }
    }

    var text: Units { finished + line }

    // MARK: Inline text

    /// Adds inline text, with each run of whitespace collapsed. `transform` sees every word.
    mutating func addInline(_ text: Units, transform: (ArraySlice<UInt16>) -> Units) {
        if isPreformatted {
            finished += text
            return
        }
        guard let first = text.first, let last = text.last else { return }
        if owedBreaks > 0 {
            if text.allSatisfy(\.isCollapsible) { return }
            startLine(owedBreaks)
        }
        var joinsPrevious = !owesSpace && !first.isCollapsible
        var foundWord = false
        for word in text.split(whereSeparator: \.isCollapsible) {
            if joinsPrevious { extendLastWord(transform(word)) } else { addWord(transform(word)) }
            joinsPrevious = false
            foundWord = true
        }
        owesSpace = (owesSpace && !foundWord) || last.isCollapsible
        owedBreaks = 0
    }

    mutating func addLineBreak() {
        if isPreformatted { finished.append(.newline) } else { startLine(1) }
    }

    /// Lets the next piece of a word go on a new line if it doesn't fit.
    mutating func allowWordBreak() {
        mayBreakWord = true
    }

    private mutating func startLine(_ count: Int) {
        finished += line
        finished.append(contentsOf: repeatElement(.newline, count: count))
        line.removeAll(keepingCapacity: true)
        lastWordStart = 0
    }

    private mutating func addWord(_ word: Units) {
        if !line.isEmpty {
            if let width, line.count + 1 + word.count > width {
                startLine(1)
            } else {
                line.append(.space)
            }
        }
        lastWordStart = line.count
        line += word
    }

    private mutating func extendLastWord(_ word: Units) {
        if mayBreakWord, let width, word.count > width - line.count {
            addWord(word)
            mayBreakWord = false
            return
        }
        if let width, lastWordStart > 0, line.count + word.count > width {
            // The longer word no longer fits after the others, so it moves to its own line.
            let lastWord = Units(line[lastWordStart...])
            line.removeSubrange((lastWordStart - 1)...)
            startLine(1)
            line = lastWord
        }
        line += word
    }

    // MARK: Blocks inside this one

    /// Adds the text of a block inside this one, at least `before` line breaks after what is here.
    mutating func addBlock(_ text: some Collection<UInt16>, before: Int, after: Int) {
        let breaks = max(owedBreaks, before)
        finished += line
        line.removeAll(keepingCapacity: true)
        lastWordStart = 0
        if finished.isEmpty {
            leadingBreaks = breaks
        } else {
            finished.append(contentsOf: repeatElement(.newline, count: breaks))
        }
        finished.append(contentsOf: text)
        owedBreaks = after
    }
}

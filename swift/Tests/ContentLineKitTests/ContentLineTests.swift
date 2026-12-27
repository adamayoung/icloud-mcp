import ContentLineKit
import Testing

/// The line-level editing contacts use, where whatever isn't edited must come back as it was.
@Suite struct ContentLineTests {
    @Test func namesAndGroups() {
        let line = ContentLine(raw: "item1.X-ABLabel:_$!<Other>!$_")
        #expect(line.group == "item1")
        #expect(line.name == "X-ABLABEL")
        #expect(line.value == "_$!<Other>!$_")
        for odd in ["no colon", "a b:c", ".X:1", "a.b.c:1", ""] {
            #expect(ContentLine(raw: odd).name.isEmpty)
            #expect(ContentLine(raw: odd).raw == odd)
        }
    }

    @Test func theValueStartsAfterTheFirstUnquotedColon() {
        let line = ContentLine(raw: "ADR;LABEL=\"1: High St\";type=HOME:;;a:b")
        #expect(line.value == ";;a:b")
        #expect(line.head == "ADR;LABEL=\"1: High St\";type=HOME:")
        #expect(ContentLine(raw: "ADR;LABEL=\"open:x").value.isEmpty)
    }

    @Test func buildsLines() {
        let line = ContentLine(
            name: "TEL", parameters: ["type=CELL", "type=pref"], value: "1", group: "item2")
        #expect(line.raw == "item2.TEL;type=CELL;type=pref:1")
        #expect(line == ContentLine(raw: line.raw))
    }

    @Test func unfoldsEveryLineEnding() {
        #expect(ContentLines.unfold("a\r\n b\n\tc\r d\r\ne") == "abcd\r\ne")
        #expect(ContentLines.parse("A:1\r\n\r\n  \nB:2\rC:3").map(\.raw) == ["A:1", "B:2", "C:3"])
    }

    @Test func foldsAtSeventyFiveCodePoints() {
        let raw = "NOTE:" + String(repeating: "😀", count: 150)
        let written = ContentLines.serialize([ContentLine(raw: raw)])
        let lengths = ContentLines.unfold(written) == raw + "\r\n"
        #expect(lengths)
        let parts = written.unicodeScalars.split(whereSeparator: { $0 == "\r" || $0 == "\n" })
        #expect(parts.map(\.count) == [75, 75, 7])
        let exact = String(repeating: "x", count: 75)
        #expect(ContentLines.serialize([ContentLine(raw: exact)]) == exact + "\r\n")
    }

    @Test func escaping() {
        #expect(VCardText.escape("a\\b,c;d\r\ne\rf\ng") == "a\\\\b\\,c\\;d\\ne\\nf\\ng")
        #expect(VCardText.structured(["Doe", nil, "Q;R"]) == "Doe;;Q\\;R")
        #expect(VCardText.unescapeSemicolons("a\\;b\\\\;c\\,d\\") == "a;b\\\\;c\\,d\\")
    }

    @Test func splitsOnUnescapedSemicolons() {
        #expect(VCardText.splitStructured("Acme\\; Co;R\\\\;;x") == ["Acme\\; Co", "R\\\\", "", "x"])
        // The TypeScript server's split adds a part after an escaped semicolon that ends one, which
        // moves the department along when an organization is edited. Deliberately not copied.
        #expect(VCardText.splitStructured("A\\;;Dept") == ["A\\;", "Dept"])
    }
}

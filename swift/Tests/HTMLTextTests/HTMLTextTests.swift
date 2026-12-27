import Foundation
import TestSupport
import Testing

@testable import HTMLText

@Suite struct HTMLTextTests {
    // MARK: The TypeScript server's own tests

    @Test func keepsTextAndLinksAndDropsImagesStylesAndScripts() {
        let text = PlainText.fromHTML(
            "<html><head><style>p{color:red}</style><script>x()</script></head><body>"
                + "<h1>Hello</h1><p>See <a href=\"https://example.com/a\">the docs</a>.</p>"
                + "<img src=\"cid:logo\"><p>Bye</p></body></html>")
        #expect(text == "Hello\n\nSee the docs [https://example.com/a].\n\nBye")
    }

    @Test func doesNotRepeatALinkWhoseTextIsTheURL() {
        #expect(
            PlainText.fromHTML("<a href=\"https://a.example/\">https://a.example/</a>")
                == "https://a.example/")
    }

    @Test func tidyNormalisesNewlinesAndCollapsesBlankRuns() {
        #expect(PlainText.tidy("a  \r\n\r\n\r\n\r\nb\r  c\n") == "a\n\nb\n  c")
    }

    @Test func tidyDropsInvisiblePaddingButKeepsJoinersInsideEmoji() {
        let padding = String(repeating: "\u{FEFF}\u{34F} \u{A0}\u{2007}", count: 50)
        #expect(
            PlainText.tidy("Thanks for your order. \(padding)\n\n\u{200D}\n\u{200D}\nHey\u{AD} there\u{200B}")
                == "Thanks for your order.\n\nHey there")
        let family = "family \u{1F468}\u{200D}\u{1F469}\u{200D}\u{1F467} here"
        #expect(PlainText.tidy(family) == family)
    }

    @Test func dropsCommentsStylesScriptsAndEmbeddedData() {
        let html =
            "<!-- a <style> --><STYLE type=\"x\">p{}</Style ><p>Hi</p><script>s()</script>"
            + "<img src=\"data:image/png;base64,AAAA\r\nBB==\"><b>there</b>"
        #expect(
            PlainText.strippingHiddenMarkup(html)
                == "<p>Hi</p><img src=\"data:image/png;base64,\"><b>there</b>")
        #expect(PlainText.strippingHiddenMarkup("<p>Hi</p><style>p{}") == "<p>Hi</p>")
        #expect(PlainText.strippingHiddenMarkup("<styled>a</styled>") == "<styled>a</styled>")
    }

    // MARK: Entities

    @Test(arguments: [
        ("&notin; &notit; &not", "∉ ¬it; ¬"),
        ("&#8217;&#x1F600;&#146;", "’😀’"),
        ("&#0;&#xD800;&#99999999999999999999;", "\u{FFFD}\u{FFFD}\u{FFFD}"),
        ("&; &#; &#x; & &nope;", "&; &#; &#x; & &nope;"),
    ])
    func readsCharacterReferences(html: String, text: String) {
        #expect(PlainText.fromHTML(html) == text)
    }

    @Test func leavesLinkParametersThatLookLikeReferences() {
        #expect(
            PlainText.fromHTML("<a href=\"https://a.example/?a=1&copy=2&amp;b=3\">x</a>")
                == "x [https://a.example/?a=1&copy=2&b=3]")
    }

    // MARK: Hostile input

    @Test func readsTextNestedTooDeepToLayOut() {
        let depth = 200_000
        let html =
            String(repeating: "<div>", count: depth) + "deep <b>down</b>"
            + String(repeating: "</div>", count: depth)
        #expect(PlainText.fromHTML(html) == "deep down")
    }

    @Test(arguments: ["<table><tr><td>", "<ul><li>", "<blockquote>", "<h4>", "<a href=x>", "<center>"])
    func survivesDeepNestingOfEveryLayout(tag: String) async {
        let html = String(repeating: tag, count: 20_000) + "end"
        // 512 KB is what macOS gives the threads that run Swift tasks. Linux gives them 8 MB.
        let text = await withCheckedContinuation { continuation in
            let thread = Thread { continuation.resume(returning: PlainText.fromHTML(html)) }
            thread.stackSize = 512 * 1024
            thread.start()
        }
        #expect(text.uppercased().contains("END"))
    }

    @Test func doesNotBuildHugeTablesFromSpans() {
        let row = "<tr><td colspan=1000000000 rowspan=1000000000>a</td><td>b</td></tr>"
        let text = PlainText.fromHTML("<table>" + String(repeating: row, count: 2000) + "</table>")
        #expect(text.utf16.count < 100_000)
        #expect(text.hasPrefix("a   b\na   b"))
    }

    @Test func doesNotPadManyRowsToOneWideCell() {
        let wide = "<tr><td>" + String(repeating: "x", count: 100_000) + "</td><td>y</td></tr>"
        let html =
            "<table>" + wide + String(repeating: "<tr><td>a</td><td>b</td></tr>", count: 10_000) + "</table>"
        #expect(PlainText.fromHTML(html).utf16.count < 9_000_000)
    }

    @Test(
        .timeLimit(.minutes(1)),
        arguments: [
            "<", "</", "</x>", "<!--", "<a ", "<b>", "&", "&#", "&nbsp", " ", "\r", "\u{200B}", "<p>",
            "</style", "<style", ";base64,", "<br>", "<title>", "<li>", "<td>",
        ])
    func staysLinearOnRepeatedInput(piece: String) {
        let input = String(repeating: piece, count: 200_000)
        _ = PlainText.fromHTML(input)
        _ = PlainText.fromHTML("<style>" + input)
        _ = PlainText.tidy(input)
        _ = PlainText.strippingHiddenMarkup("<style>" + input)
    }

    @Test func oddNumbersOnListsAndCells() {
        #expect(PlainText.fromHTML("<ol start=99999999999><li>a</ol>") == "1. a")
        #expect(PlainText.fromHTML("<ol start=2147483647><li>a<li>b</ol>") == "2147483647. a\n 2147483648. b")
        #expect(PlainText.fromHTML("<ol type=i start=3999><li>a<li>b</ol>") == "mmmcmxcix. a\n 4000.      b")
        #expect(PlainText.fromHTML("<table><tr><td colspan=-1>a<td colspan=x>b</table>") == "a   b")
    }
}

/// What the TypeScript server answers for the shared cases (docs/parity.md).
@Suite struct HTMLTextParityTests {
    struct Case<Input: Decodable, Output: Decodable>: Decodable {
        let id: String
        let input: Input
        let expected: Output
    }
    struct HTMLInput: Decodable { let html: String }
    struct HTMLOutput: Decodable { let text: String, stripped: String }
    struct TextValue: Decodable { let text: String }

    func cases<Input: Decodable, Output: Decodable>(
        _ operation: String, _: Case<Input, Output>.Type
    ) throws -> [Case<Input, Output>] {
        let file = try Data(contentsOf: RepoPaths.fixtures.appending(path: "parity/\(operation).jsonl"))
        return try file.split(separator: UInt8(ascii: "\n")).map {
            try JSONDecoder().decode(Case<Input, Output>.self, from: $0)
        }
    }

    @Test func htmlBodiesMatch() throws {
        let cases = try cases("mail.html", Case<HTMLInput, HTMLOutput>.self)
        #expect(cases.count >= 200)
        for item in cases {
            #expect(PlainText.fromHTML(item.input.html) == item.expected.text, "\(item.id)")
            #expect(PlainText.strippingHiddenMarkup(item.input.html) == item.expected.stripped, "\(item.id)")
        }
    }

    @Test func tidiedTextMatches() throws {
        let cases = try cases("mail.tidy", Case<TextValue, TextValue>.self)
        #expect(cases.count >= 100)
        for item in cases {
            #expect(
                Array(PlainText.tidy(item.input.text).utf16) == Array(item.expected.text.utf16), "\(item.id)")
        }
    }
}

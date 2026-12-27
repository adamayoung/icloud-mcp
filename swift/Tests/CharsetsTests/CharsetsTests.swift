import Foundation
import Testing

@testable import Charsets

@Suite struct CharsetsTests {
    @Test(
        arguments: [
            ("iso-8859-1", [0x43, 0x61, 0x66, 0xE9, 0x80], "Café€"),
            ("ISO-8859-2", [0xB1, 0xE6], "ąć"),
            ("windows-1251", [0xCF, 0xF0, 0xE8], "При"),
            ("koi8-r", [0xF0, 0xD2, 0xC9], "При"),
            ("windows-1255", [0xF9, 0xEC, 0xE5, 0xED], "שלום"),
            ("windows-1258", [0x41, 0x42], "AB"),
            ("windows-874", [0xCA, 0xC7], "สว"),
            ("shift_jis", [0x93, 0xFA, 0x96, 0x7B, 0xB1], "日本ｱ"),
            ("euc-jp", [0xC6, 0xFC, 0xCB, 0xDC, 0xA1, 0xC1], "日本～"),
            ("iso-2022-jp", [0x1B, 0x24, 0x42, 0x46, 0x7C, 0x4B, 0x5C, 0x1B, 0x28, 0x42, 0x21], "日本!"),
            ("gb2312", [0xD6, 0xD0, 0xCE, 0xC4], "中文"),
            ("big5", [0xA4, 0xA4, 0xA4, 0xE5], "中文"),
            ("euc-kr", [0xC7, 0xD1, 0xB1, 0xDB], "한글"),
            ("utf-16", [0xFF, 0xFE, 0x41, 0x00, 0x3D, 0xD8, 0x00, 0xDE], "A😀"),
            ("utf-16be", [0x00, 0x41, 0x20, 0xAC], "A€"),
            ("utf-8", [0xEF, 0xBB, 0xBF, 0x41], "A"),
        ] as [(String, [UInt8], String)])
    func decodes(charset: String, bytes: [UInt8], text: String) {
        #expect(TextDecoder.decode(Data(bytes), charset: charset) == text)
    }

    @Test(arguments: [nil, "", "no-such-charset", "../../etc", "UTF-8//TRANSLIT", "utf-8"] as [String?])
    func readsAnythingElseAsUTF8(charset: String?) {
        #expect(TextDecoder.decode(Data("Café".utf8), charset: charset) == "Café")
    }

    @Test(arguments: ["Shift_JIS", " shift_jis ", "\"SHIFT_JIS\"", "'sjis'", "shift_jis; format=flowed"])
    func labelsMayBeUntidy(charset: String) {
        #expect(TextDecoder.decode(Data([0x93, 0xFA]), charset: charset) == "日")
    }

    @Test(
        arguments: [
            ("utf-8", [0x41, 0xE6, 0x97], "A\u{FFFD}"), ("utf-16le", [0x41, 0x00, 0x42], "A\u{FFFD}"),
            ("shift_jis", [0x93, 0xFA, 0x96], "日\u{FFFD}"), ("gbk", [0xD6, 0xD0, 0xCE], "中\u{FFFD}"),
        ] as [(String, [UInt8], String)])
    func keepsTheTextBeforeACutOffCharacter(charset: String, bytes: [UInt8], text: String) {
        #expect(TextDecoder.decode(Data(bytes), charset: charset) == text)
    }

    @Test func skipsBytesThatMeanNothingAndGoesOn() {
        #expect(TextDecoder.decode(Data([0x93, 0xFA, 0xFF, 0x41]), charset: "shift_jis") == "日\u{FFFD}A")
    }

    @Test func decodesTextLongerThanTheBuffer() {
        let bytes = Data(Array(repeating: [0x93, 0xFA, 0xFF] as [UInt8], count: 300_000).joined())
        let text = TextDecoder.decode(bytes, charset: "shift_jis")
        #expect(text.unicodeScalars.count == 600_000)
        #expect(text.hasSuffix("日\u{FFFD}"))
    }

    @Test func readsASliceOfALargerBuffer() {
        let data = Data([0, 0, 0xEF, 0xBB, 0xBF, 0x41, 0x42])[2...]
        #expect(TextDecoder.decode(data, charset: nil) == "AB")
        #expect(TextDecoder.decode(data.dropFirst(3), charset: "latin1") == "AB")
    }

    /// The system converter knows every encoding that has a label, so none quietly falls back.
    @Test func everyEncodingIsInstalled() {
        for name in CharsetLabel.systemNames {
            #expect(SystemDecoder.isInstalled(name), "\(name)")
        }
    }
}

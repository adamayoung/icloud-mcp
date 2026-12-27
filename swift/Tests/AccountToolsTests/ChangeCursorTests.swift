import Foundation
import JSONKit
import TestSupport
import Testing

@testable import AccountTools

@Suite struct ChangeCursorTests {
    static func cases(_ kind: String) throws -> [JSON] {
        let file = RepoPaths.fixtures.appending(path: "tokens/cursors.json")
        return try #require(try JSON(parsing: Data(contentsOf: file))[kind]?.arrayValue)
    }

    @Test(arguments: try cases("decodes"))
    func readsCursorsTheTypeScriptServerIssued(_ sample: JSON) throws {
        let cursor = try ChangeCursor(decoding: try #require(sample["cursor"]?.stringValue))
        let value = try JSON(parsing: JSONEncoder().encode(cursor))
        #expect(value == sample["value"])
        #expect(try ChangeCursor(decoding: cursor.encoded()) == cursor)
    }

    @Test(arguments: try cases("refused"))
    func refusesWhatItDidNotIssue(_ sample: JSON) throws {
        let text = try #require(sample["cursor"]?.stringValue)
        #expect(throws: ChangeCursor.Invalid.self) { try ChangeCursor(decoding: text) }
    }

    @Test func refusesOtherAlphabetsAndTokensOutOfBounds() throws {
        let good = try ChangeCursor(issued: 1).encoded()
        #expect(throws: ChangeCursor.Invalid.self) { try ChangeCursor(decoding: good + "=") }
        #expect(throws: ChangeCursor.Invalid.self) { try ChangeCursor(decoding: good + "\n") }
        let long = try ChangeCursor(issued: 1, calendars: ["a": String(repeating: "x", count: 2049)])
            .encoded()
        #expect(throws: ChangeCursor.Invalid.self) { try ChangeCursor(decoding: long) }
    }

    @Test func doesNotInflatePastTheLimit() throws {
        let bomb = try Deflate.compress(Data(repeating: 0x20, count: 20_000_000))
        #expect(bomb.count < 24_000)
        #expect(throws: Deflate.Failure.self) { try Deflate.decompress(bomb, limit: 256 * 1024) }
        let text = bomb.base64EncodedString()
            .replacing("+", with: "-").replacing("/", with: "_").replacing("=", with: "")
        #expect(throws: ChangeCursor.Invalid.self) { try ChangeCursor(decoding: "c2." + text) }

        let exact = Data(repeating: 7, count: 1000)
        #expect(try Deflate.decompress(Deflate.compress(exact), limit: 1000) == exact)
        #expect(throws: Deflate.Failure.self) {
            try Deflate.decompress(Deflate.compress(exact), limit: 999)
        }
    }
}

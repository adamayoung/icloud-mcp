import Foundation
import JSONKit
import TestSupport
import Testing

@Suite struct JSONTests {
    struct Hashes: Decodable {
        struct Binding: Decodable {
            var value: JSON
            var canonical: String
        }
        var binding: [Binding]
    }

    @Test func canonicalTextMatchesTheTypeScriptServer() throws {
        let data = try Data(contentsOf: RepoPaths.fixtures.appending(path: "tokens/hashes.json"))
        let cases = try JSONDecoder().decode(Hashes.self, from: data).binding
        #expect(!cases.isEmpty)
        for item in cases { #expect(item.value.canonicalText == item.canonical) }
    }

    /// Expected values are what Node prints.
    @Test(arguments: [
        (1.0, "1"), (-0.0, "0"), (0.1, "0.1"), (-1.5, "-1.5"), (123.456, "123.456"),
        (1e20, "100000000000000000000"),
        (1e21, "1e+21"), (1.25e21, "1.25e+21"), (0.000001, "0.000001"), (0.00000123, "0.00000123"),
        (1e-7, "1e-7"),
        (1.5e-9, "1.5e-9"), (Double.leastNonzeroMagnitude, "5e-324"),
        (1.7976931348623157e308, "1.7976931348623157e+308"),
        (100, "100"), (1e16, "10000000000000000"), (.nan, "null"), (.infinity, "null"),
    ])
    func numbersAreWrittenAsJavaScriptWritesThem(value: Double, text: String) {
        #expect(JSON.double(value).text == text)
    }

    @Test func nilLeavesAKeyOutAndNullKeepsIt() {
        let missing: String? = nil
        let object: JSON = [
            "z": "last letter first", "out": missing.map { JSON($0) }, "null": JSON(missing), "also": .null,
            "list": [1, true],
        ]
        #expect(object.text == #"{"z":"last letter first","null":null,"also":null,"list":[1,true]}"#)
    }

    @Test func prettyTextMatchesJavaScript() {
        let value: JSON = ["a": [], "b": [:], "c": [1, ["d": "e"]]]
        #expect(
            value.prettyText == """
                {
                  "a": [],
                  "b": {},
                  "c": [
                    1,
                    {
                      "d": "e"
                    }
                  ]
                }
                """
        )
    }

    @Test func equalityIgnoresKeyOrderAndNumberSpelling() {
        let a: JSON = ["x": 1, "y": ["p": 2.0, "q": nil]]
        let b: JSON = ["y": ["p": 2], "x": 1.0]
        #expect(a == b)
        #expect(a.hashValue == b.hashValue)
        #expect(a != ["x": 1])
        #expect(JSON.bool(true) != .int(1))
    }

    @Test func objectsReplaceInPlaceAndRemove() {
        var object: JSONObject = ["a": 1, "b": 2, "c": 3]
        object["b"] = 20
        object["a"] = nil
        object["d"] = 4
        #expect(object.keys == ["b", "c", "d"])
        #expect(object["c"] == 3)
        #expect(object.merging(["c": 5, "e": 6]).json.text == #"{"b":20,"c":5,"d":4,"e":6}"#)
    }

    @Test func readsBackWhatItWrites() throws {
        let value: JSON = ["a": [1, -2.5, "é\u{2028}\u{1F389}", true, .null], "b": ["c": false]]
        #expect(try JSON(parsing: value.text) == value)
        #expect(try JSONDecoder().decode(JSON.self, from: JSONEncoder().encode(value)) == value)
        #expect(throws: (any Error).self) { try JSON(parsing: "{") }
    }
}

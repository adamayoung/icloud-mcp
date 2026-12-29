import Foundation
import TestSupport
import Testing

@testable import RecurParity

/// Runs the cases stored in `test/fixtures/parity/` through the same code the Node runner talks
/// to, and expects the answers ical.js gave when the cases were stored.
@Suite struct StoredCasesTests {
    static func cases(_ operation: String) throws -> [(id: String, line: String, expected: NSDictionary)] {
        let url = RepoPaths.fixtures.appending(path: "parity/\(operation).jsonl")
        let text = try String(contentsOf: url, encoding: .utf8)
        return try text.split(separator: "\n", omittingEmptySubsequences: true).map { line in
            let entry = try #require(
                try JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any])
            let id = try #require(entry["id"] as? String)
            let expected = try #require(entry["expected"] as? NSDictionary)
            return (id, String(line), expected)
        }
    }

    static func check(_ operation: String, atLeast count: Int) throws {
        let cases = try cases(operation)
        #expect(cases.count >= count)
        var different: [String] = []
        for entry in cases {
            let reply = RecurParity.answer(entry.line)
            let output = reply["output"] as? NSDictionary
            if output != entry.expected {
                different.append(entry.id)
            }
        }
        #expect(different.isEmpty, "\(different.count) of \(cases.count) differ: \(different.prefix(10))")
    }

    @Test func rulesMatchICALJS() throws {
        try Self.check("recur.rule", atLeast: 300)
    }

    @Test func seriesMatchICALJS() throws {
        try Self.check("recur.series", atLeast: 150)
    }

    @Test func unknownOperationIsUnsupported() {
        let reply = RecurParity.answer(#"{"id":"x","op":"nope","input":{}}"#)
        #expect(reply["unsupported"] as? Bool == true)
    }
}

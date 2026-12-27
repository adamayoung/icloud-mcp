import Foundation
import ICloudCore
import TestSupport
import Testing

@testable import ICloudContacts

/// Holds the vCard code to the answers the TypeScript server gives, which
/// `test/fixtures/parity/contacts.*.jsonl` records.
@Suite struct ParityCorpusTests {
    @Test func readsCardsAsTheTypeScriptServerDoes() throws {
        for item in try ParityCase.load("contacts.read") {
            let card = try #require(item.input["vcard"] as? String)
            let parsed = VCardReader.parse(card, id: ContactID(rawValue: "card/x.vcf"))
            let answer = try JSONSerialization.jsonObject(
                with: JSONEncoder().encode(parsed), options: .fragmentsAllowed)
            #expect(answer as? NSObject == item.expected, "\(item.id)")
        }
    }

    @Test func writesCardsAsTheTypeScriptServerDoes() throws {
        for item in try ParityCase.load("contacts.write") {
            let fields = try JSONDecoder().decode(
                ContactChanges.self, from: JSONSerialization.data(withJSONObject: item.input["fields"] ?? [:])
            )
            let expected = try #require(item.expected as? [String: String])
            do {
                let card =
                    if let stored = item.input["vcard"] as? String {
                        try VCardEditor.apply(fields, to: stored)
                    } else {
                        try VCardEditor.create(fields)
                    }
                // Swift calls differently encoded accents equal; what is saved has to be the same bytes.
                #expect(Data(card.utf8) == expected["vcard"].map { Data($0.utf8) }, "\(item.id): \(card)")
            } catch ICloudError.refused(let message) {
                #expect(expected == ["refused": message], "\(item.id)")
            }
        }
    }
}

private struct ParityCase {
    var id: String
    var input: [String: Any]
    var expected: NSObject

    static func load(_ operation: String) throws -> [ParityCase] {
        let file = RepoPaths.fixtures.appending(path: "parity/\(operation).jsonl")
        let cases = try Data(contentsOf: file).split(separator: UInt8(ascii: "\n")).map { line in
            let object = try #require(try JSONSerialization.jsonObject(with: line) as? [String: Any])
            return ParityCase(
                id: try #require(object["id"] as? String),
                input: try #require(object["input"] as? [String: Any]),
                expected: try #require(object["expected"] as? NSObject)
            )
        }
        try #require(!cases.isEmpty)
        return cases
    }
}

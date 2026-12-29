import Foundation
import ICloudCore
import JSONKit
import TestSupport
import Testing

@testable import ICloudContacts

/// Holds the vCard code to the answers the TypeScript server gives, which
/// `test/fixtures/parity/contacts.*.jsonl` records.
@Suite struct ParityCorpusTests {
    @Test func readsCardsAsTheTypeScriptServerDoes() throws {
        for item in try cases(of: "contacts.read") {
            let card = try #require(item["input"]?["vcard"]?.stringValue)
            let parsed = VCardReader.parse(card, id: ContactID(rawValue: "card/x.vcf"))
            let answer =
                parsed.map { ["contact": $0.contact.json, "isGroup": .bool($0.isGroup)] } ?? JSON.null
            #expect(answer == item["expected"], "\(String(describing: item["id"]))")
        }
    }

    @Test func writesCardsAsTheTypeScriptServerDoes() throws {
        for item in try cases(of: "contacts.write") {
            let fields = try JSONDecoder().decode(
                ContactChanges.self, from: Data(try #require(item["input"]?["fields"]).text.utf8))
            var answer: JSON
            do {
                if let stored = item["input"]?["vcard"]?.stringValue {
                    answer = ["vcard": .string(try VCardEditor.apply(fields, to: stored))]
                } else {
                    answer = ["vcard": .string(try VCardEditor.create(fields))]
                }
            } catch ICloudError.refused(let message) {
                answer = ["refused": .string(message)]
            }
            #expect(answer == item["expected"], "\(String(describing: item["id"]))")
        }
    }

    private func cases(of operation: String) throws -> [JSON] {
        let file = RepoPaths.fixtures.appending(path: "parity/\(operation).jsonl")
        let cases = try Data(contentsOf: file).split(separator: UInt8(ascii: "\n"))
            .map { try JSON(parsing: Data($0)) }
        try #require(!cases.isEmpty)
        return cases
    }
}

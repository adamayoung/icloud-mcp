import DAVTestSupport
import Foundation
import ICloudContacts
import JSONKit
import MCPToolKit
import TestSupport
import Testing
import ToolTestSupport

@testable import ContactsTools

/// Holds the tools to what the TypeScript server answered for the same cards, recorded over HTTP in
/// `test/fixtures/blackbox`. Tokens, times and new ids are placeholders there.
@Suite struct RecordedAnswerTests {
    private let tester: ToolTester

    init() {
        let book = FakeAddressBook()
        // The recording's fake iCloud numbers its versions this way.
        book["jane.vcf"]?.etag = "\"v1\""
        tester = ToolTester(
            ContactsTools(contacts: ICloudContactsProvider(transport: book.iCloud, advice: .tools)))
    }

    @Test(
        arguments: [
            ("search-contacts", "contacts_search_contacts", ["query": "jane"]),
            ("search-contacts-phone", "contacts_search_contacts", ["query": "07700 900123"]),
            ("search-contacts-none", "contacts_search_contacts", ["query": "zebra"]),
            ("get-contact", "contacts_get_contact", ["contactId": "card/jane.vcf"]),
            ("get-contact-missing", "contacts_get_contact", ["contactId": "card/nope.vcf"]),
        ] as [(String, String, JSONObject)])
    func reads(recording: String, tool: String, arguments: JSONObject) async throws {
        let recorded = try recorded(recording)
        let output = try await tester.call(tool, arguments)
        if output.isError {
            #expect(output.content == [.text(try #require(recorded["error"]?.stringValue))])
        } else {
            #expect(output.structured?.json == recorded["result"])
        }
    }

    @Test(
        arguments: [
            (
                "create-contact", "contacts_create_contact",
                [
                    "given": "Zoë", "family": "O'Neil", "organization": "Acme, Ltd",
                    "emails": [["label": "work", "value": "zoe@example.com"]],
                    "phones": [["label": "mobile", "value": "+44 7700 900999"]],
                    "birthday": "1990-05-17", "note": "Line one\nLine two",
                ]
            ),
            (
                "update-contact", "contacts_update_contact",
                ["contactId": "card/jane.vcf", "jobTitle": "Director", "note": .null]
            ),
        ] as [(String, String, JSONObject)])
    func writes(recording: String, tool: String, arguments: JSONObject) async throws {
        let recorded = try recorded(recording)
        let (preview, done) = try await tester.confirm(tool, arguments)
        #expect(try withPlaceholders(preview) == recorded["preview"])
        #expect(try withPlaceholders(done) == recorded["done"])

        let audit = try JSON(parsing: withPlaceholders(try #require(tester.audits.first).text))
        #expect(audit["target"] == recorded["audit"]?["target"])

        var confirmed = arguments
        confirmed["confirmToken"] = preview.structured?["confirmToken"]
        #expect(try withPlaceholders(try await tester.call(tool, confirmed)) == recorded["again"])
    }

    private func recorded(_ name: String) throws -> JSON {
        try JSON(
            parsing: Data(contentsOf: RepoPaths.fixtures.appending(path: "blackbox/\(name).json")))
    }

    private func withPlaceholders(_ output: ToolOutput) throws -> JSON {
        guard let structured = output.structured else {
            guard case .text(let message) = output.content.first else { return .null }
            return .string(message)
        }
        return try JSON(parsing: withPlaceholders(structured.json.text))
    }

    private func withPlaceholders(_ text: String) -> String {
        text.replacing(/[0-9A-F]{8}(-[0-9A-F]{4}){3}-[0-9A-F]{12}/, with: "<id 1>")
            .replacing(/"token-[0-9]+"/, with: "\"<confirmToken>\"")
            .replacing(/"expiresAt":"[^"]+"/, with: "\"expiresAt\":\"<time>\"")
            .replacing(/"updated":"[^"]+"/, with: "\"updated\":\"<now>\"")
    }
}

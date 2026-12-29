import DAVTestSupport
import Testing

@testable import ICloudContacts

@Suite struct ContactMatchingTests {
    private func contact(_ card: String, id: String = "card/x.vcf") throws -> Contact {
        try #require(VCardReader.parse(card, id: ContactID(rawValue: id))).contact
    }

    @Test(arguments: [
        "jane", "DOE", "jane acme", "chief", "jane.doe@acme", "7700 900123", "7700900123", "jd",
        "Doe, Jane", "JANÉ", "07700 900123", "07700900123", "(07700) 900-123", "+44 7700 900123",
        "+447700900123", "00447700900123", "+44 20 7946 0000", "02079460000",
    ])
    func matches(query: String) throws {
        #expect(ContactMatching.matches(try contact(Cards.jane), query: query))
    }

    @Test(arguments: [
        "bob", "jane bob", "999", "london", "07700 900124", "+44 7700 900999", "+1 7700 900",
    ])
    func doesNotMatch(query: String) throws {
        #expect(!ContactMatching.matches(try contact(Cards.jane), query: query))
    }

    @Test(arguments: [
        ("+44 7700 900123", "07700 900123", true),
        ("07700900123", "(07700) 900-123", true),
        ("0800 123 456", "0800123456", true),
        ("+44 7700 900123", "07700 900124", false),
        ("123", "0123", false),
        ("", "", false),
    ])
    func comparesPhoneNumbers(first: String, second: String, same: Bool) {
        #expect(ContactMatching.isSamePhone(first, second) == same)
    }

    @Test func findsDuplicatesByNameEmailOrPhone() throws {
        let existing = [
            try contact(Cards.jane, id: "card/jane.vcf"),
            try contact(Cards.bob, id: "card/bob.vcf"),
            try contact(Cards.acme, id: "card/acme.vcf"),
        ]
        let new = Contact(
            summary: ContactSummary(
                id: ContactID(rawValue: ""),
                name: "dr jane q doe",
                emails: [LabelledValue(value: "BOB@example.org")],
                phones: [LabelledValue(value: "+44 800 123456")]
            )
        )
        let found = ContactMatching.possibleDuplicates(of: new, in: existing)
        #expect(found.map(\.id.rawValue) == ["card/acme.vcf", "card/bob.vcf", "card/jane.vcf"])
        #expect(found.first?.name == "Acme Ltd")
    }

    /// As the TypeScript server's `localeCompare` sorts them, not by code point.
    @Test func sortsNamesAsAPersonWould() {
        let names = ["Zoë", "Émile", "zoe", "Agnes", "emile", "Åsa", "123 Taxis", "O'Brien", "Eve"]
        let contacts = names.map {
            Contact(summary: ContactSummary(id: ContactID(rawValue: $0), name: $0))
        }
        #expect(
            ContactMatching.sorted(contacts).map(\.summary.name) == [
                "123 Taxis", "Agnes", "Åsa", "emile", "Émile", "Eve", "O'Brien", "zoe", "Zoë",
            ])
    }
}

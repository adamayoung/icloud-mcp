import DAVTestSupport
import Testing

@testable import ICloudContacts

@Suite struct VCardReaderTests {
    private func read(_ card: String, id: String = "card/x.vcf") throws -> Contact {
        try #require(VCardReader.parse(card, id: ContactID(rawValue: id))).contact
    }

    @Test func readsAnAppleCardWithGroupedLabels() throws {
        let expected = Contact(
            summary: ContactSummary(
                id: ContactID(rawValue: "card/jane.vcf"),
                name: "Dr Jane Q Doe",
                organization: "Acme Ltd",
                emails: [
                    LabelledValue(label: "other", value: "jane@example.com", primary: true),
                    LabelledValue(label: "work", value: "jane.doe@acme.example"),
                ],
                phones: [
                    LabelledValue(label: "mobile", value: "+44 7700 900123", primary: true),
                    LabelledValue(label: "studio", value: "020 7946 0000"),
                ]
            ),
            uid: "jane-uid",
            structuredName: StructuredName(prefix: "Dr", given: "Jane", middle: "Q", family: "Doe"),
            nickname: "JD",
            department: "Research",
            jobTitle: "Chief Scientist",
            addresses: [
                PostalAddress(
                    label: "home",
                    primary: true,
                    street: "1 High St",
                    city: "London",
                    postalCode: "N1 1AA",
                    country: "United Kingdom"
                )
            ],
            urls: [LabelledValue(label: "homepage", value: "https://jane.example.com", primary: true)],
            birthday: "1980-02-29",
            dates: [LabelledValue(label: "anniversary", value: "2010-06-12", primary: true)],
            relatedNames: [LabelledValue(label: "spouse", value: "John Doe", primary: true)],
            note: "Met at the conference\nLikes tea",
            hasPhoto: true,
            updated: "2026-01-01T00:00:00Z"
        )
        #expect(try read(Cards.jane, id: "card/jane.vcf") == expected)
    }

    @Test func unescapesSemicolonsButNotAnEscapedBackslashBeforeOne() throws {
        let card = Cards.bob(
            adding: #"item1.NICKNAME:B\;B"#,
            #"TITLE;X-A="p:q":Dev\; Ops\, QA"#,
            "NOTE:one\\\r\n ; two\\\\\\; three\\\\n four\\nfive"
        ).replacing("FN:Bob Builder", with: #"FN:Bob\; Builder"#)
        let contact = try read(card)
        #expect(contact.summary.name == "Bob; Builder")
        #expect(contact.nickname == "B;B")
        #expect(contact.jobTitle == "Dev; Ops, QA")
        #expect(contact.note == "one; two\\; three\\n four\nfive")
    }

    @Test func labelsFaxNumbersAsFax() throws {
        let card = Cards.bob(
            adding: "TEL;type=WORK;type=FAX:1",
            "TEL;type=FAX;type=HOME;type=pref:2",
            "TEL;type=FAX:3",
            "TEL;type=OTHER;type=FAX:4",
            "item1.TEL:5",
            "item1.X-ABLabel:_$!<WorkFAX>!$_",
            "TEL;type=WORK;type=VOICE:6"
        )
        #expect(
            try read(card).summary.phones.map(\.label) == [
                "work fax", "home fax", "fax", "other fax", "work fax", "work",
            ])
    }

    @Test func namesACompanyAfterItsOrganization() throws {
        #expect(try read(Cards.acme).summary.name == "Acme Ltd")
    }

    /// Apple writes a birthday without a year as 1604.
    @Test func readsABirthdayWithoutAYear() throws {
        #expect(try read(Cards.bob).birthday == "--03-15")
    }

    @Test func flagsGroups() {
        let id = ContactID(rawValue: "card/x.vcf")
        #expect(VCardReader.parse(Cards.group, id: id)?.isGroup == true)
        #expect(VCardReader.parse(Cards.jane, id: id)?.isGroup == false)
    }

    @Test(arguments: ["", "not a vcard", "BEGIN:VCALENDAR\r\nEND:VCALENDAR\r\n"])
    func refusesWhatIsNotAVCard(text: String) {
        #expect(VCardReader.parse(text, id: ContactID(rawValue: "x")) == nil)
    }

    /// Cutting by UTF-16 length must not leave half an emoji.
    @Test func shortensLongNotes() throws {
        let note = try #require(
            try read(Cards.bob(adding: "NOTE:a" + String(repeating: "👋", count: 6_000))).note)
        #expect(note.utf16.count == 10_000)
        #expect(note.hasSuffix("👋…"))
    }
}

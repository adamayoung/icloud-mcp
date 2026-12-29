import Foundation
import ICloudCore
import DAVTestSupport
import Testing

@testable import ICloudContacts

@Suite struct VCardEditorTests {
    @Test func leavesACardUnchangedWhenNothingDiffers() throws {
        let same = ContactChanges(given: .set("Jane"), jobTitle: .set("Chief Scientist"))
        #expect(try VCardEditor.apply(same, to: Cards.jane) == Cards.jane)
    }

    /// Every line the edit isn't about goes back as it was stored, in the same order.
    @Test func keepsEveryLineAnEditDoesNotTouch() throws {
        let custom = Cards.jane.replacing(
            "END:VCARD",
            with: "X-SOCIALPROFILE;type=x;x-user=me:https://example.com/me\r\n"
                + "item9.IMPP;X-SERVICE-TYPE=Skype:skype:jane\r\nX-ODD;p=\"a:b\":\\q \\; raw\r\nEND:VCARD")
        let edited = try VCardEditor.apply(ContactChanges(jobTitle: .set("CTO"), note: .clear), to: custom)
        let isEdited = { (line: Substring) in line.hasPrefix("TITLE") || line.hasPrefix("NOTE") }
        let unfolded = { (card: String) in card.replacing("\r\n ", with: "").split(separator: "\r\n") }
        #expect(unfolded(edited).filter { !isEdited($0) } == unfolded(custom).filter { !isEdited($0) })
        #expect(edited.contains("TITLE:CTO\r\n"))
        #expect(!edited.contains("NOTE"))
    }

    /// Swift calls these two spellings of é equal, but they are different bytes on the card.
    @Test func seesAChangeOfAccentEncoding() throws {
        let stored = Cards.bob(adding: "NICKNAME:Ren\u{E9}")
        let edited = try VCardEditor.apply(ContactChanges(nickname: .set("Rene\u{301}")), to: stored)
        #expect(edited.utf8.elementsEqual(Cards.bob(adding: "NICKNAME:Rene\u{301}").utf8))
        let before = try VCardEditor.read(stored)
        #expect(VCardEditor.changedFields(from: before, to: try VCardEditor.read(edited)) == [.nickname])
    }

    // MARK: Display name

    @Test func keepsAChosenDisplayNameWhenOnlyTheOrganizationChanges() throws {
        let mum = Cards.bob.replacing("FN:Bob Builder", with: "FN:Mum")
        let edited = try VCardEditor.apply(ContactChanges(organization: .set("Acme")), to: mum)
        let contact = try VCardEditor.read(edited)
        #expect(contact.summary.name == "Mum")
        #expect(contact.summary.organization == "Acme")
    }

    @Test(arguments: ["FN:Bob Builder", "FN:Mum"])
    func rebuildsTheDisplayNameWhenTheNameChanges(line: String) throws {
        let card = Cards.bob.replacing("FN:Bob Builder", with: line)
        let edited = try VCardEditor.apply(ContactChanges(given: .set("Robert")), to: card)
        #expect(try VCardEditor.read(edited).summary.name == "Robert Builder")
    }

    @Test func keepsACompanysDisplayNameInStepWithIt() throws {
        let card = Cards.bob(adding: "ORG:Acme")
            .replacing("N:Builder;Bob;;;", with: "N:;;;;")
            .replacing("FN:Bob Builder", with: "FN:Acme")
        let edited = try VCardEditor.apply(ContactChanges(organization: .set("Acme Ltd")), to: card)
        #expect(try VCardEditor.read(edited).summary.name == "Acme Ltd")
    }

    @Test func refusesToLeaveNoName() {
        let refusal = ICloudError.refused("A contact needs at least a name or an organization.")
        #expect(throws: refusal) {
            try VCardEditor.apply(ContactChanges(given: .clear, family: .clear), to: Cards.bob)
        }
        #expect(throws: refusal) {
            try VCardEditor.create(ContactChanges(emails: [ContactEntry(value: "a@b.example")]))
        }
    }

    // MARK: Organization

    private static let deep = Cards.bob(adding: #"ORG:Acme\, Inc;Eng,R\;D;Team A;Squad\;1"#)

    @Test(arguments: [
        (ContactChanges(department: .set("Ops")), #"ORG:Acme\, Inc;Ops;Team A;Squad\;1"#),
        (ContactChanges(organization: .set("Globex")), #"ORG:Globex;Eng,R\;D;Team A;Squad\;1"#),
        (ContactChanges(department: .clear), #"ORG:Acme\, Inc;;Team A;Squad\;1"#),
    ])
    func keepsUnitsBelowTheDepartment(changes: ContactChanges, line: String) throws {
        let edited = try VCardEditor.apply(changes, to: Self.deep)
        #expect(edited.contains(line + "\r\n"))
        #expect(try VCardEditor.read(edited).subDepartments == ["Team A", "Squad;1"])
    }

    @Test func showsTheUnitsGoingWhenBothAreCleared() throws {
        let edited = try VCardEditor.apply(
            ContactChanges(organization: .clear, department: .clear), to: Self.deep)
        #expect(!edited.contains("ORG:"))
        let changed = VCardEditor.changedFields(
            from: try VCardEditor.read(Self.deep), to: try VCardEditor.read(edited))
        #expect(changed == [.organization, .department, .subDepartments])
    }

    @Test func dropsEmptyTrailingUnits() throws {
        let edited = try VCardEditor.apply(
            ContactChanges(department: .clear), to: Cards.bob(adding: "ORG:Acme;Eng;"))
        #expect(edited.contains("ORG:Acme\r\n"))
    }

    // MARK: Text

    @Test func roundTripsSemicolonsAndBackslashesWithoutAddingMore() throws {
        let changes = ContactChanges(
            nickname: .set("B;B"), jobTitle: .set("Dev; Ops"), note: .set("a; b\\; c\\"))
        let once = try VCardEditor.apply(changes, to: Cards.bob)
        #expect(try VCardEditor.read(once).note == "a; b\\; c\\")
        #expect(try VCardEditor.apply(changes, to: once) == once)
    }

    @Test func aNoteCannotAddProperties() throws {
        let card = try VCardEditor.create(
            ContactChanges(given: .set("Eve"), note: .set("hi\r\nEND:VCARD\r\nBEGIN:VCARD\nFN:x")))
        #expect(card.contains(#"NOTE:hi\nEND:VCARD\nBEGIN:VCARD\nFN:x"# + "\r\n"))
        #expect(card.split(separator: "\r\n").count { $0.hasSuffix("END:VCARD") } == 1)
    }

    @Test func foldsLongLines() throws {
        let note = String(repeating: "word ", count: 60) + "\nnext line, with comma"
        let card = try VCardEditor.create(ContactChanges(family: .set("O'Brien, Jr"), note: .set(note)))
        #expect(card.split(separator: "\r\n").allSatisfy { $0.unicodeScalars.count <= 75 })
        #expect(try VCardEditor.read(card).note == note)
    }

    // MARK: Lists

    @Test func keepsStoredEntriesAndPutsNewLabelsInAFreshGroup() throws {
        let emails = [
            ContactEntry(label: "work", value: "jane.doe@acme.example"),
            ContactEntry(label: "Book Club", value: "jane@books.example", primary: true),
        ]
        let edited = try VCardEditor.apply(ContactChanges(emails: emails), to: Cards.jane)
        #expect(edited.contains("EMAIL;type=INTERNET;type=WORK:jane.doe@acme.example\r\n"))
        #expect(edited.contains("item7.EMAIL;type=INTERNET;type=pref:jane@books.example\r\n"))
        #expect(edited.contains("item7.X-ABLabel:Book Club\r\n"))
        // The removed email's label went with it; other groups' labels stayed.
        #expect(!edited.contains("item1."))
        #expect(edited.contains("item2.X-ABLabel:Studio"))
    }

    @Test func writesFaxLabelsAsTypesAndKeepsStoredFaxLines() throws {
        let phones = [
            ContactEntry(label: "work fax", value: "1"),
            ContactEntry(label: "Home Fax", value: "2"),
            ContactEntry(label: "other", value: "3"),
        ]
        let edited = try VCardEditor.apply(
            ContactChanges(phones: phones), to: Cards.bob(adding: "TEL;type=WORK;type=FAX;type=VOICE:1"))
        #expect(edited.contains("TEL;type=WORK;type=FAX;type=VOICE:1\r\n"))
        #expect(edited.contains("TEL;type=HOME;type=FAX:2\r\n"))
        #expect(edited.contains("X-ABLabel:_$!<Other>!$_\r\n"))
        #expect(
            try VCardEditor.read(edited).summary.phones.map(\.label) == ["work fax", "home fax", "other"])
    }

    @Test func anEmptyListRemovesEveryEntry() throws {
        let edited = try VCardEditor.apply(ContactChanges(phones: []), to: Cards.jane)
        #expect(!edited.contains("TEL"))
        #expect(!edited.contains("Studio"))
    }

    // MARK: Dates and stamps

    @Test func writesBirthdaysWithoutAYearTheWayAppleDoes() throws {
        let edited = try VCardEditor.apply(ContactChanges(birthday: .set("--12-25")), to: Cards.bob)
        #expect(edited.contains("BDAY;X-APPLE-OMIT-YEAR=1604;VALUE=date:1604-12-25\r\n"))
        #expect(try VCardEditor.read(edited).birthday == "--12-25")
        let cleared = try VCardEditor.apply(ContactChanges(birthday: .clear), to: Cards.bob)
        #expect(try VCardEditor.read(cleared).birthday == nil)
    }

    @Test func stampsRevisionAndUID() throws {
        let now = Date(timeIntervalSince1970: 1_796_292_000.987)
        let stamped = try VCardEditor.stamp(Cards.jane, at: now, uid: "NEW")
        #expect(stamped.contains("REV:2026-12-03T10:00:00Z\r\n"))
        #expect(stamped.contains("UID:NEW\r\n"))
        #expect(!stamped.contains("jane-uid"))
        #expect(stamped.split(separator: "\r\n").count { $0.hasPrefix("REV:") } == 1)
    }

    @Test func marksACardWithOnlyAnOrganizationAsACompany() throws {
        let card = try VCardEditor.create(ContactChanges(organization: .set("Globex")))
        #expect(card.contains("X-ABShowAs:COMPANY\r\n"))
        #expect(card.contains("N:;;;;\r\n"))
    }
}

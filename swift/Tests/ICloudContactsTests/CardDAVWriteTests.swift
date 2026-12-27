import DAVKit
import DAVTestSupport
import Foundation
import ICloudCore
import Testing

@testable import ICloudContacts

@Suite struct CardDAVWriteTests {
    private static let jane = ContactID(rawValue: "card/jane.vcf")

    @Test func planningACreateChangesNothingAndIsRepeatable() async throws {
        let book = FakeAddressBook()
        let fields = ContactChanges(given: .set("Robert"), emails: [ContactEntry(value: "BOB@example.org")])
        let plan = try await book.contacts().planCreate(fields)
        #expect(
            plan.action
                == .create(
                    addressBook: "card",
                    possibleDuplicates: [
                        PossibleDuplicate(id: ContactID(rawValue: "card/bob.vcf"), name: "Bob Builder")
                    ]
                ))
        #expect(plan.after.summary.name == "Robert")
        #expect(try await book.contacts().planCreate(fields) == plan)
        #expect(book.puts.isEmpty)
    }

    @Test func savesANewContactOnce() async throws {
        let book = FakeAddressBook()
        let contacts = try book.contacts()
        let saved = try await contacts.commit(contacts.planCreate(ContactChanges(given: .set("Sam"))))
        #expect(saved.contact.summary.id.rawValue == "card/NEW-UID.vcf")
        #expect(saved.contact.uid == "NEW-UID")
        #expect(saved.version == "\"etag-2\"")

        let put = try #require(book.puts.first)
        #expect(book.puts.count == 1)
        #expect(put.headers["If-None-Match"] == "*")
        #expect(put.headers["If-Match"] == nil)
        #expect(put.headers["Content-Type"] == "text/vcard; charset=utf-8")
        #expect(book["NEW-UID.vcf"]?.data.contains("REV:2026-12-03T10:00:00Z\r\n") == true)
        #expect(try await contacts.contact(saved.contact.summary.id).contact == saved.contact)
    }

    /// The whole path: read through the XML, edited, written back. Only the edited lines differ.
    @Test func updatesWithIfMatchAndKeepsEverythingElse() async throws {
        let book = FakeAddressBook()
        let contacts = try book.contacts()
        let plan = try await contacts.planUpdate(
            Self.jane, changes: ContactChanges(nickname: .clear, jobTitle: .set("CTO")))
        #expect(plan.changed == [.nickname, .jobTitle])
        #expect(book["jane.vcf"]?.data == Cards.jane)

        let saved = try await contacts.commit(plan)
        #expect(saved.contact.jobTitle == "CTO")
        let put = try #require(book.puts.first)
        #expect(put.url.absoluteString == FakeAddressBook.book + "jane.vcf")
        #expect(put.headers["If-Match"] == "\"etag-1\"")
        #expect(put.headers["If-None-Match"] == nil)

        let stored = try #require(book["jane.vcf"]?.data)
        let edited = ["NICKNAME", "TITLE", "REV"]
        let kept = { (card: String) in
            card.split(separator: "\r\n").filter { line in !edited.contains { line.hasPrefix($0) } }
        }
        #expect(kept(stored) == kept(Cards.jane))
        #expect(stored.contains("PHOTO"))
    }

    @Test func writesNothingWhenTheCardChangedAfterThePlan() async throws {
        let book = FakeAddressBook()
        let contacts = try book.contacts()
        let plan = try await contacts.planUpdate(Self.jane, changes: ContactChanges(jobTitle: .set("CTO")))
        book["jane.vcf"]?.etag = "\"edited-on-iphone\""
        await #expect(
            throws: ICloudError.changedSincePreview(
                "The contact changed in iCloud after the preview, so nothing was saved. Call again "
                    + "without confirmToken for a new preview.")
        ) { try await contacts.commit(plan) }
        #expect(book["jane.vcf"]?.data == Cards.jane)
        // A new plan is for the new version, so a token for the old one no longer fits.
        let next = try await contacts.planUpdate(Self.jane, changes: ContactChanges(jobTitle: .set("CTO")))
        #expect(next != plan)
    }

    @Test func neverReplacesAnExistingCardWhenCreating() async throws {
        let book = FakeAddressBook(["NEW-UID.vcf": Cards.bob])
        let contacts = try book.contacts()
        let plan = try await contacts.planCreate(ContactChanges(given: .set("Sam")))
        await #expect(
            throws: ICloudError.changedSincePreview(
                "A contact with that id already exists, so nothing was saved.")
        ) { try await contacts.commit(plan) }
        #expect(book["NEW-UID.vcf"]?.data == Cards.bob)
    }

    @Test func refusesAnUpdateThatChangesNothing() async throws {
        let contacts = try FakeAddressBook().contacts()
        await #expect(
            throws: ICloudError.refused("Nothing to change: the contact already has those values.")
        ) { try await contacts.planUpdate(Self.jane, changes: ContactChanges(given: .set("Jane"))) }
    }

    /// Without an ETag a write could replace something it never read.
    @Test func refusesAnUpdateWithoutAVersion() async throws {
        let book = FakeAddressBook()
        book["jane.vcf"]?.etag = nil
        let contacts = try book.contacts()
        await #expect(
            throws: ICloudError.refused(
                "iCloud did not say which version of the contact this is, so it was not changed")
        ) { try await contacts.planUpdate(Self.jane, changes: ContactChanges(given: .set("X"))) }
    }

    @Test func refusesToUpdateAGroup() async throws {
        let contacts = try FakeAddressBook().contacts()
        await #expect(throws: ICloudError.self) {
            try await contacts.planUpdate(
                ContactID(rawValue: "card/group.vcf"), changes: ContactChanges(given: .set("X")))
        }
    }

    @Test func saysAWriteMayHaveBeenSavedWhenICloudFails() async throws {
        let book = FakeAddressBook(routes: [
            { $0.method == "PUT" ? DAVResponse(status: 504) : nil }
        ])
        let contacts = try book.contacts()
        let plan = try await contacts.planCreate(ContactChanges(given: .set("Sam")))
        await #expect(
            throws: ICloudError.unconfirmedWrite(
                "iCloud Contacts returned HTTP 504; the change may or may not have been saved. "
                    + "Look for the contact with contacts_search_contacts before trying again.")
        ) { try await contacts.commit(plan) }
        #expect(book.puts.count == 1)
    }

    @Test func theProviderMakesClientsForTheCallsCredentials() async throws {
        let book = FakeAddressBook()
        let provider = ICloudContactsProvider(transport: book.iCloud)
        let reader = provider.reader(for: try FakeICloud.credentials())
        #expect(try await reader.search("bob", limit: 5).contacts.count == 1)
        #expect(book.requests.allSatisfy { $0.headers["Authorization"] == FakeICloud.authorization })
    }
}

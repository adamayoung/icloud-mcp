import DAVKit
import DAVTestSupport
import Foundation
import ICloudCore
import Testing

@testable import ICloudContacts

@Suite struct CardDAVReadTests {
    @Test func searchesAndSortsWithoutGroups() async throws {
        let book = FakeAddressBook()
        let result = try await book.contacts().search("acme", limit: 25)
        #expect(result.contacts.map(\.name) == ["Acme Ltd", "Dr Jane Q Doe"])
        #expect(result.contacts.map(\.id.rawValue) == ["card/acme.vcf", "card/jane.vcf"])
        #expect(!result.truncated)
        #expect(Set(book.requests.map(\.method)) == ["PROPFIND", "REPORT"])
        #expect(try await book.contacts().search("team", limit: 25).contacts.isEmpty)
    }

    @Test func appliesTheLimit() async throws {
        let result = try await FakeAddressBook().contacts().search("e", limit: 1)
        #expect(result.contacts.count == 1)
        #expect(result.truncated)
    }

    @Test func fetchesLargeAddressBooksInBatchesOf100() async throws {
        let cards = Dictionary(uniqueKeysWithValues: (0..<230).map { ("c\($0).vcf", Cards.bob) })
        let book = FakeAddressBook(cards)
        #expect(try await book.contacts().search("bob", limit: 500).contacts.count == 230)
        let counts = book.requests.filter { $0.method == "REPORT" }
            .map { FakeICloud.body($0).split(separator: "<d:href>").count - 1 }
        #expect(counts == [100, 100, 30])
    }

    @Test func sendsNoReportForAnEmptyAddressBook() async throws {
        let book = FakeAddressBook([:])
        #expect(try await book.contacts().search("bob", limit: 5).contacts.isEmpty)
        #expect(!book.requests.contains { $0.method == "REPORT" })
    }

    @Test func readsOneContactWithItsVersion() async throws {
        let id = ContactID(rawValue: "card/jane.vcf")
        let record = try await FakeAddressBook().contacts().contact(id)
        #expect(record.version == "\"etag-1\"")
        #expect(record.contact == VCardReader.parse(Cards.jane, id: id)?.contact)
    }

    @Test(arguments: ["card/nobody.vcf", "card/group.vcf"])
    func reportsMissingContactsAndGroupsAsNotFound(id: String) async throws {
        let contacts = try FakeAddressBook().contacts()
        await #expect(
            throws: ICloudError.notFound(
                "No contact with id \(id). Use contacts_search_contacts to find ids.")
        ) { try await contacts.contact(ContactID(rawValue: id)) }
    }

    @Test(arguments: [
        "../x.vcf", "card/../x.vcf", "card/a/b.vcf", "nocard", "/card/x.vcf", "card/..", "card/", "",
        "card/a\\b.vcf",
    ])
    func refusesIDsThatCouldLeaveTheHome(id: String) async throws {
        let book = FakeAddressBook()
        let contacts = try book.contacts()
        await #expect(throws: ICloudError.refused("Invalid contact id: \(id)")) {
            try await contacts.contact(ContactID(rawValue: id))
        }
        #expect(book.requests.isEmpty)
    }

    /// Characters that mean something in a URL stay part of the resource's name.
    @Test func encodesTheResourceName() async throws {
        let book = FakeAddressBook()
        let contacts = try book.contacts()
        await #expect(throws: ICloudError.self) {
            try await contacts.contact(ContactID(rawValue: "card/a?b#c%2F..&é.vcf"))
        }
        let body = FakeICloud.body(try #require(book.requests.last))
        #expect(body.contains("<d:href>/123456/carddav/card/a%3Fb%23c%252F..%26%C3%A9.vcf</d:href>"))
    }

    @Test func passesOnRejectedCredentials() async throws {
        let contacts = try FakeAddressBook(routes: [{ _ in DAVResponse(status: 401) }]).contacts()
        await #expect(throws: ICloudError.authenticationRejected) {
            try await contacts.search("jane", limit: 5)
        }
    }

    // MARK: Diagnosis

    @Test func diagnosesAWorkingConnection() async throws {
        let diagnosis = try await FakeAddressBook().contacts().diagnose()
        #expect(diagnosis.ok)
        #expect(diagnosis.host == "contacts.icloud.com")
        #expect(diagnosis.homeHost == "p42-contacts.icloud.com")
        #expect(
            diagnosis.steps.map(\.step) == [
                "find principal and address book home", "list address books", "count contacts",
            ])
        #expect(diagnosis.steps.map(\.detail) == [nil, "1 address books", "4 vCards"])
    }

    @Test(arguments: [
        (401, "iCloud rejected the Apple ID or app-specific password", true), (503, "HTTP 503", false),
        (404, "HTTP 404", false),
    ])
    func stopsTheDiagnosisAtTheFirstFailure(status: Int, error: String, rejected: Bool) async throws {
        let book = FakeAddressBook(routes: [{ _ in DAVResponse(status: status) }])
        let diagnosis = try await book.contacts().diagnose()
        #expect(!diagnosis.ok)
        #expect(diagnosis.steps.count == 1)
        #expect(diagnosis.steps.first?.error == error)
        #expect(diagnosis.steps.first?.credentialsRejected == rejected)
    }
}

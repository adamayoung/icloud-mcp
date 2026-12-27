import ICloudContacts
import ICloudCore
import Testing

/// Written outside the module, as tool tests and the real client will be.
struct FakeContacts: ContactsWriting {
    func search(_ query: String, limit: Int) async throws -> ContactSearchResult {
        ContactSearchResult(contacts: [], truncated: false)
    }

    func contact(_ id: ContactID) async throws -> ContactRecord {
        throw ICloudError.notFound("No contact with that id")
    }

    func diagnose() async -> DAVDiagnosis {
        DAVDiagnosis(ok: true, host: "contacts.icloud.com", steps: [])
    }

    func planCreate(_ fields: ContactChanges) async throws -> PlannedContactWrite {
        let id = ContactID(rawValue: "card/new.vcf")
        let after = Contact(summary: ContactSummary(id: id, name: fields.given.applied(to: nil) ?? ""))
        return PlannedContactWrite(
            kind: .create, id: id, after: after, changed: [.name], vCard: "BEGIN:VCARD")
    }

    func planUpdate(_ id: ContactID, changes: ContactChanges) async throws -> PlannedContactWrite {
        throw ICloudError.refused("Nothing to change")
    }

    func commit(_ plan: PlannedContactWrite) async throws -> ContactRecord {
        ContactRecord(contact: plan.after, version: "\"1\"")
    }
}

struct FakeContactsProvider: ContactsProviding {
    func reader(for credentials: AppleCredentials) -> any ContactsReading { FakeContacts() }
    func writer(for credentials: AppleCredentials) -> any ContactsWriting { FakeContacts() }
}

@Suite struct ContactsAPITests {
    @Test func planningTwiceGivesAnEqualPlan() async throws {
        let credentials = try AppleCredentials(appleID: "you@icloud.com", appPassword: "secret")
        let contacts = FakeContactsProvider().writer(for: credentials)
        let changes = ContactChanges(given: .set("Jane"))
        let first = try await contacts.planCreate(changes)
        let second = try await contacts.planCreate(changes)
        #expect(first == second)
        #expect(try await contacts.commit(first).contact.summary.name == "Jane")
    }

    @Test func changesKeepEverythingByDefault() {
        let changes = ContactChanges()
        #expect(changes.given.isKeep && changes.note.isKeep && changes.emails == nil)
    }

    /// There is no way to ask for a delete.
    @Test func writesAreCreateAndUpdateOnly() {
        #expect(PlannedContactWrite.Kind.create.rawValue == "create")
        #expect(PlannedContactWrite.Kind.update.rawValue == "update")
        #expect(ContactField.allCases.count == 13)
    }
}

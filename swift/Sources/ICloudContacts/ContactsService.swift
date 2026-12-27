public import ICloudCore

/// Reads one account's contacts over CardDAV. Sends only PROPFIND and REPORT. Errors are
/// ``ICloudError``.
public protocol ContactsReading: Sendable {
    /// Contacts whose name, organisation, emails, phones or other fields match every word of
    /// `query`, sorted by name. Groups are left out.
    func search(_ query: String, limit: Int) async throws -> ContactSearchResult

    func contact(_ id: ContactID) async throws -> ContactRecord

    /// Checks the CardDAV connection step by step. Never throws: a failure is a failed step.
    func diagnose() async -> DAVDiagnosis
}

/// Creates and updates contacts. There is no delete, for contacts or groups.
public protocol ContactsWriting: ContactsReading {
    /// Works out a new contact. Changes nothing.
    func planCreate(_ fields: ContactChanges) async throws -> PlannedContactWrite

    /// Works out an update to one contact. Changes nothing.
    func planUpdate(_ id: ContactID, changes: ContactChanges) async throws -> PlannedContactWrite

    /// Writes a plan with one conditional PUT inside the caller's own address book. Throws
    /// ``ICloudError/changedSincePreview(_:)`` when the card is no longer at the plan's version.
    func commit(_ plan: PlannedContactWrite) async throws -> ContactRecord
}

/// Makes a contacts client for one tool call with that call's credentials. Tests pass a fake.
public protocol ContactsProviding: Sendable {
    func reader(for credentials: AppleCredentials) -> any ContactsReading
    func writer(for credentials: AppleCredentials) -> any ContactsWriting
}

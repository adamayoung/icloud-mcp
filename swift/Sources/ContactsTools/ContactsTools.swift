import Foundation
public import ICloudContacts
import ICloudCore
import JSONKit
public import MCPToolKit

/// The MCP tools for contacts, wrapping `ICloudContacts`.
public struct ContactsTools: ToolModule {
    public let name = "contacts"
    private let contacts: any ContactsProviding

    public init(contacts: any ContactsProviding) {
        self.contacts = contacts
    }

    public var tools: [ToolDefinition] { [search, get, create, update] }

    // MARK: Reading

    private var search: ToolDefinition {
        .read(
            "contacts_search_contacts",
            title: "Search contacts",
            description: "Find iCloud contacts whose name, nickname, organization, job title, email or phone "
                + "number contains every word of the query (ignoring case and accents; phone numbers "
                + "match however they are written, e.g. 07700 900123 finds +44 7700 900123). Returns names, "
                + "emails and phones, sorted by name, with the id to pass to contacts_get_contact. Groups are "
                + "left out. Changes nothing.",
            parameters: [ContactParameters.query, ContactParameters.limit],
            annotatesTitle: true
        ) { arguments, context in
            let found = try await contacts.reader(for: context.credentials)
                .search(try arguments[ContactParameters.query], limit: try arguments[ContactParameters.limit])
            return .json([
                "count": JSON(found.contacts.count), "truncated": .bool(found.truncated),
                "contacts": JSON(found.contacts),
            ])
        }
    }

    private var get: ToolDefinition {
        .read(
            "contacts_get_contact",
            title: "Get contact",
            description: "Get one iCloud contact in full: names, organization, emails, phones, postal "
                + "addresses, URLs, birthday and other dates, related names and note. Photos are not "
                + "returned. Changes nothing.",
            parameters: [ContactParameters.contactID],
            annotatesTitle: true
        ) { arguments, context in
            let id = ContactID(rawValue: try arguments[ContactParameters.contactID])
            let record = try await contacts.reader(for: context.credentials).contact(id)
            return .json(["contact": record.contact.json])
        }
    }

    // MARK: Writing

    private var create: ToolDefinition {
        .write(
            "contacts_create_contact",
            title: "Create contact",
            description: "Add a new contact to iCloud Contacts. Needs at least a name or an organization. "
                + "Without confirmToken it changes nothing and returns a preview (the contact as it "
                + "will be saved, plus any existing contacts with the same name, email or phone, so "
                + "you can offer contacts_update_contact instead) and a confirmToken. Call again with "
                + "the same arguments and the token, once the user agrees, to save it.",
            parameters: ContactParameters.newFields,
            annotatesTitle: true
        ) { arguments, context in
            let writer = contacts.writer(for: context.credentials)
            let fields = try Self.changes(in: arguments)
            return try await context.confirm(
                plan: { try await writer.planCreate(fields) },
                preview: Self.preview,
                commit: { try await Self.commit($0, with: writer) },
                audit: Self.auditLabels
            )
        }
    }

    private var update: ToolDefinition {
        .write(
            "contacts_update_contact",
            title: "Update contact",
            description:
                "Change fields of an existing iCloud contact. Fields left out stay as they are, null "
                + "clears one, and emails, phones, addresses and urls each replace the whole list "
                + "(get the contact first to keep entries). Everything else on the card (photo, other "
                + "dates, related names, social profiles) is kept. Without confirmToken it changes "
                + "nothing and returns a preview of each changed field (from, to) and a confirmToken. "
                + "Call again with the same arguments and the token, once the user agrees, to save. "
                + "Contact groups cannot be changed.",
            destructive: true,
            parameters: [ContactParameters.contactID] + ContactParameters.changedFields,
            annotatesTitle: true
        ) { arguments, context in
            let id = ContactID(rawValue: try arguments[ContactParameters.contactID])
            let changes = try Self.changes(in: arguments)
            guard changes != ContactChanges() else {
                throw ToolError("Nothing to change: pass at least one field to update.")
            }
            let writer = contacts.writer(for: context.credentials)
            return try await context.confirm(
                plan: { try await writer.planUpdate(id, changes: changes) },
                preview: Self.preview,
                commit: { try await Self.commit($0, with: writer) },
                audit: Self.auditLabels
            )
        }
    }

    /// The fields a call sets. The arguments have the names and shapes `ContactChanges` reads.
    private static func changes(in arguments: ToolArguments) throws -> ContactChanges {
        try JSONDecoder().decode(ContactChanges.self, from: Data(JSON.object(arguments.json).text.utf8))
    }

    private static func preview(_ plan: PlannedContactWrite) -> JSONObject {
        switch plan.action {
        case .create(let addressBook, let duplicates):
            [
                "action": "create contact",
                "addressBookId": .string(addressBook),
                "contact": .object(object(plan.changed) { plan.after.json($0) }),
                "possibleDuplicates": .array(
                    duplicates.map { ["id": .string($0.id.rawValue), "name": .string($0.name)] }),
            ]
        case .update(let before, let version):
            [
                "action": "update contact",
                "contactId": .string(before.summary.id.rawValue),
                "name": .string(before.summary.name),
                "changes": .object(
                    object(plan.changed) { ["from": before.json($0), "to": plan.after.json($0)] }),
                // Ties the token to this version of the card: an edit since then means a new preview.
                "version": .string(version),
            ]
        }
    }

    private static func object(_ fields: [ContactField], _ value: (ContactField) -> JSON) -> JSONObject {
        var object = JSONObject()
        for field in fields { object[field.rawValue] = value(field) }
        return object
    }

    private static func commit(
        _ plan: PlannedContactWrite, with writer: any ContactsWriting
    ) async throws -> JSONObject {
        let saved = try await writer.commit(plan).contact
        return ["contactId": .string(saved.summary.id.rawValue), "contact": saved.json]
    }

    /// Which contact, and for an update which fields. Never their values.
    private static func auditLabels(_ plan: PlannedContactWrite, _ result: JSONObject?) -> JSONObject {
        switch plan.action {
        case .create(let addressBook, _):
            [
                "name": .string(plan.after.summary.name), "addressBookId": .string(addressBook),
                "contactId": result?["contactId"],
            ]
        case .update(let before, _):
            [
                "contactId": .string(before.summary.id.rawValue), "name": .string(before.summary.name),
                "fields": .string(plan.changed.map(\.rawValue).joined(separator: ",")),
            ]
        }
    }

    // MARK: Errors

    public func message(for error: any Error) -> String? {
        guard case ICloudError.unavailable(let upstream) = error else { return nil }
        return switch (upstream.code, upstream.status) {
        case ("WRITE_REDIRECTED", _): "iCloud redirected the change, so nothing was saved"
        case ("NO_ADDRESS_BOOK", _): "iCloud did not return an address book"
        case ("ETIMEDOUT", _): "Request to iCloud Contacts timed out"
        case (nil, let status?): "iCloud Contacts returned HTTP \(status)"
        default: nil
        }
    }
}

import ICloudContacts
import ICloudCore

/// The contacts operations of `test/parity/contacts.ts`.
let contactsOperations: [Operation] = [
    Operation("contacts.read") { (input: ContactsReadInput) in
        VCardReader.parse(input.vcard, id: ContactID(rawValue: "card/x.vcf"))
    },
    Operation("contacts.write") { (input: ContactsWriteInput) in
        do {
            if let stored = input.vcard {
                return ["vcard": try VCardEditor.apply(input.fields, to: stored)]
            }
            return ["vcard": try VCardEditor.create(input.fields)]
        } catch ICloudError.refused(let message) {
            return ["refused": message]
        }
    },
]

private struct ContactsReadInput: Decodable {
    var vcard: String
}

private struct ContactsWriteInput: Decodable {
    /// The stored card, or nil to create one.
    var vcard: String?
    var fields: ContactChanges
}

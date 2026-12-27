public import ICloudCore

/// A labelled email, phone or URL as the caller sends it.
public struct ContactEntry: Sendable, Equatable, Decodable {
    public var label: String?
    public var value: String
    public var primary: Bool?

    public init(
        label: String? = nil,
        value: String,
        primary: Bool? = nil
    ) {
        self.label = label
        self.value = value
        self.primary = primary
    }
}

/// A postal address as the caller sends it.
public struct ContactAddressEntry: Sendable, Equatable, Decodable {
    public var label: String?
    public var primary: Bool?
    public var poBox: String?
    public var extended: String?
    public var street: String?
    public var city: String?
    public var region: String?
    public var postalCode: String?
    public var country: String?

    public init(
        label: String? = nil,
        primary: Bool? = nil,
        poBox: String? = nil,
        extended: String? = nil,
        street: String? = nil,
        city: String? = nil,
        region: String? = nil,
        postalCode: String? = nil,
        country: String? = nil
    ) {
        self.label = label
        self.primary = primary
        self.poBox = poBox
        self.extended = extended
        self.street = street
        self.city = city
        self.region = region
        self.postalCode = postalCode
        self.country = country
    }
}

/// The fields a caller can set. `.keep` leaves a field as it is, `.clear` removes it, and a list
/// replaces the whole list (an empty one clears it). Every vCard property a change does not touch is
/// kept.
public struct ContactChanges: Sendable, Equatable {
    public var prefix: Change<String>
    public var given: Change<String>
    public var middle: Change<String>
    public var family: Change<String>
    public var suffix: Change<String>
    public var nickname: Change<String>
    public var organization: Change<String>
    public var department: Change<String>
    public var jobTitle: Change<String>
    public var emails: [ContactEntry]?
    public var phones: [ContactEntry]?
    public var addresses: [ContactAddressEntry]?
    public var urls: [ContactEntry]?
    /// `YYYY-MM-DD`, or `--MM-DD` without a year.
    public var birthday: Change<String>
    public var note: Change<String>

    public init(
        prefix: Change<String> = .keep,
        given: Change<String> = .keep,
        middle: Change<String> = .keep,
        family: Change<String> = .keep,
        suffix: Change<String> = .keep,
        nickname: Change<String> = .keep,
        organization: Change<String> = .keep,
        department: Change<String> = .keep,
        jobTitle: Change<String> = .keep,
        emails: [ContactEntry]? = nil,
        phones: [ContactEntry]? = nil,
        addresses: [ContactAddressEntry]? = nil,
        urls: [ContactEntry]? = nil,
        birthday: Change<String> = .keep,
        note: Change<String> = .keep
    ) {
        self.prefix = prefix
        self.given = given
        self.middle = middle
        self.family = family
        self.suffix = suffix
        self.nickname = nickname
        self.organization = organization
        self.department = department
        self.jobTitle = jobTitle
        self.emails = emails
        self.phones = phones
        self.addresses = addresses
        self.urls = urls
        self.birthday = birthday
        self.note = note
    }
}

/// The fields a write can change, in the order previews list them.
public enum ContactField: String, Sendable, Equatable, CaseIterable {
    case name, structuredName, nickname, organization, department, subDepartments, jobTitle
    case emails, phones, addresses, urls, birthday, note
}

/// An existing contact with the same name, email or phone number as a new one.
public struct PossibleDuplicate: Sendable, Equatable {
    public var id: ContactID
    public var name: String

    public init(id: ContactID, name: String) {
        self.id = id
        self.name = name
    }
}

/// A contact write that has been worked out but not made.
///
/// Planning reads iCloud and builds the new card, and changes nothing. The preview shows what the
/// plan holds; ``ContactsWriting/commit(_:)`` then writes `vCard`. Planning the same change twice
/// gives an equal plan, so a confirm token can be bound to it.
public struct PlannedContactWrite: Sendable, Equatable {
    public enum Action: Sendable, Equatable {
        /// Adds a card to this address book. The card's id is chosen when it is saved, since a random
        /// one here would make every plan different.
        case create(addressBook: String, possibleDuplicates: [PossibleDuplicate])
        /// Replaces the card, only if it is still at `version`, the ETag that was read.
        case update(before: Contact, version: String)
    }

    public var action: Action
    /// The contact as it will be. Its id is empty when creating.
    public var after: Contact
    /// The fields that differ from the contact as it is now, or that a new contact has.
    public var changed: [ContactField]
    /// The card that would be written. Never shown to a model or logged.
    public var vCard: String

    public init(
        action: Action,
        after: Contact,
        changed: [ContactField],
        vCard: String
    ) {
        self.action = action
        self.after = after
        self.changed = changed
        self.vCard = vCard
    }
}

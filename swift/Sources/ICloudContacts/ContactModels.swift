/// Identifies one contact: `<address book>/<resource>.vcf`, as search returns it.
public struct ContactID: Sendable, Hashable, RawRepresentable {
    public var rawValue: String

    public init(rawValue: String) {
        self.rawValue = rawValue
    }
}

/// An email, phone, URL, date or related name with its label.
public struct LabelledValue: Sendable, Hashable {
    /// `home`, `work`, `mobile`, a custom label... or nil when the card gives none.
    public var label: String?
    public var value: String
    /// Marked as the preferred entry of its kind.
    public var primary: Bool

    public init(
        label: String? = nil,
        value: String,
        primary: Bool = false
    ) {
        self.label = label
        self.value = value
        self.primary = primary
    }
}

/// A postal address on a contact.
public struct PostalAddress: Sendable, Hashable {
    public var label: String?
    public var primary: Bool
    public var poBox: String?
    public var extended: String?
    public var street: String?
    public var city: String?
    public var region: String?
    public var postalCode: String?
    public var country: String?

    public init(
        label: String? = nil,
        primary: Bool = false,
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

/// What a search returns for each contact.
public struct ContactSummary: Sendable, Equatable {
    public var id: ContactID
    public var name: String
    public var organization: String?
    public var emails: [LabelledValue]
    public var phones: [LabelledValue]

    public init(
        id: ContactID,
        name: String,
        organization: String? = nil,
        emails: [LabelledValue] = [],
        phones: [LabelledValue] = []
    ) {
        self.id = id
        self.name = name
        self.organization = organization
        self.emails = emails
        self.phones = phones
    }
}

/// The parts of a person's name.
public struct StructuredName: Sendable, Hashable {
    public var prefix: String?
    public var given: String?
    public var middle: String?
    public var family: String?
    public var suffix: String?

    public init(
        prefix: String? = nil,
        given: String? = nil,
        middle: String? = nil,
        family: String? = nil,
        suffix: String? = nil
    ) {
        self.prefix = prefix
        self.given = given
        self.middle = middle
        self.family = family
        self.suffix = suffix
    }
}

/// A whole contact.
public struct Contact: Sendable, Equatable {
    public var summary: ContactSummary
    public var uid: String?
    public var structuredName: StructuredName
    public var nickname: String?
    public var department: String?
    /// Units below the department. Read-only.
    public var subDepartments: [String]
    public var jobTitle: String?
    public var addresses: [PostalAddress]
    public var urls: [LabelledValue]
    /// `YYYY-MM-DD`, or `--MM-DD` when the year is unknown.
    public var birthday: String?
    /// Other dates (anniversaries and custom ones) with their labels.
    public var dates: [LabelledValue]
    public var relatedNames: [LabelledValue]
    public var note: String?
    public var hasPhoto: Bool
    /// When the card was last changed, if it says.
    public var updated: String?

    public init(
        summary: ContactSummary,
        uid: String? = nil,
        structuredName: StructuredName = StructuredName(),
        nickname: String? = nil,
        department: String? = nil,
        subDepartments: [String] = [],
        jobTitle: String? = nil,
        addresses: [PostalAddress] = [],
        urls: [LabelledValue] = [],
        birthday: String? = nil,
        dates: [LabelledValue] = [],
        relatedNames: [LabelledValue] = [],
        note: String? = nil,
        hasPhoto: Bool = false,
        updated: String? = nil
    ) {
        self.summary = summary
        self.uid = uid
        self.structuredName = structuredName
        self.nickname = nickname
        self.department = department
        self.subDepartments = subDepartments
        self.jobTitle = jobTitle
        self.addresses = addresses
        self.urls = urls
        self.birthday = birthday
        self.dates = dates
        self.relatedNames = relatedNames
        self.note = note
        self.hasPhoto = hasPhoto
        self.updated = updated
    }
}

/// Contacts matching a search, sorted by name.
public struct ContactSearchResult: Sendable, Equatable {
    public var contacts: [ContactSummary]
    /// More contacts matched than the limit allowed.
    public var truncated: Bool

    public init(
        contacts: [ContactSummary],
        truncated: Bool
    ) {
        self.contacts = contacts
        self.truncated = truncated
    }
}

/// A contact and the version of it that was read.
public struct ContactRecord: Sendable, Equatable {
    public var contact: Contact
    /// The card's ETag. A write is only made against the version its preview read.
    public var version: String?

    public init(
        contact: Contact,
        version: String? = nil
    ) {
        self.contact = contact
        self.version = version
    }
}

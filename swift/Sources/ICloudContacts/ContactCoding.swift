import ICloudCore

// How contacts look as JSON: what the tools show, and what they take. Fields without a value are
// written as null rather than left out, so a reader can tell "none" from "not returned".

extension LabelledValue: Encodable {
    private enum CodingKeys: CodingKey { case label, value, primary }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(label, forKey: .label)
        try container.encode(value, forKey: .value)
        try container.encode(primary, forKey: .primary)
    }
}

extension PostalAddress: Encodable {
    private enum CodingKeys: CodingKey {
        case label, primary, poBox, extended, street, city, region, postalCode, country
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(label, forKey: .label)
        try container.encode(primary, forKey: .primary)
        try container.encode(poBox, forKey: .poBox)
        try container.encode(extended, forKey: .extended)
        try container.encode(street, forKey: .street)
        try container.encode(city, forKey: .city)
        try container.encode(region, forKey: .region)
        try container.encode(postalCode, forKey: .postalCode)
        try container.encode(country, forKey: .country)
    }
}

extension StructuredName: Encodable {
    private enum CodingKeys: CodingKey { case prefix, given, middle, family, suffix }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(prefix, forKey: .prefix)
        try container.encode(given, forKey: .given)
        try container.encode(middle, forKey: .middle)
        try container.encode(family, forKey: .family)
        try container.encode(suffix, forKey: .suffix)
    }
}

extension ContactSummary: Encodable {
    private enum CodingKeys: CodingKey { case id, name, organization, emails, phones }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id.rawValue, forKey: .id)
        try container.encode(name, forKey: .name)
        try container.encode(organization, forKey: .organization)
        try container.encode(emails, forKey: .emails)
        try container.encode(phones, forKey: .phones)
    }
}

extension Contact: Encodable {
    private enum CodingKeys: CodingKey {
        case uid, structuredName, nickname, department, subDepartments, jobTitle, addresses, urls
        case birthday, dates, relatedNames, note, hasPhoto, updated
    }

    /// The summary's fields sit beside the others, not under a key of their own.
    public func encode(to encoder: any Encoder) throws {
        try summary.encode(to: encoder)
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(uid, forKey: .uid)
        try container.encode(structuredName, forKey: .structuredName)
        try container.encode(nickname, forKey: .nickname)
        try container.encode(department, forKey: .department)
        try container.encode(subDepartments, forKey: .subDepartments)
        try container.encode(jobTitle, forKey: .jobTitle)
        try container.encode(addresses, forKey: .addresses)
        try container.encode(urls, forKey: .urls)
        try container.encode(birthday, forKey: .birthday)
        try container.encode(dates, forKey: .dates)
        try container.encode(relatedNames, forKey: .relatedNames)
        try container.encode(note, forKey: .note)
        try container.encode(hasPhoto, forKey: .hasPhoto)
        try container.encode(updated, forKey: .updated)
    }
}

extension ContactChanges: Decodable {
    private enum CodingKeys: CodingKey {
        case prefix, given, middle, family, suffix, nickname, organization, department, jobTitle
        case emails, phones, addresses, urls, birthday, note
    }

    /// A field that is left out is kept, and null clears it.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        func change(_ key: CodingKeys) throws -> Change<String> {
            guard container.contains(key) else { return .keep }
            return try container.decode(String?.self, forKey: key).map(Change.set) ?? .clear
        }
        self.init(
            prefix: try change(.prefix),
            given: try change(.given),
            middle: try change(.middle),
            family: try change(.family),
            suffix: try change(.suffix),
            nickname: try change(.nickname),
            organization: try change(.organization),
            department: try change(.department),
            jobTitle: try change(.jobTitle),
            emails: try container.decodeIfPresent([ContactEntry].self, forKey: .emails),
            phones: try container.decodeIfPresent([ContactEntry].self, forKey: .phones),
            addresses: try container.decodeIfPresent([ContactAddressEntry].self, forKey: .addresses),
            urls: try container.decodeIfPresent([ContactEntry].self, forKey: .urls),
            birthday: try change(.birthday),
            note: try change(.note)
        )
    }
}

import ICloudCore
public import JSONKit

// How contacts look as JSON: what the tools show, and what they take. Fields without a value are
// null rather than left out, so a reader can tell "none" from "not returned".

extension LabelledValue: JSONRepresentable {
    public var json: JSON {
        ["label": JSON(label), "value": .string(value), "primary": .bool(primary)]
    }
}

extension PostalAddress: JSONRepresentable {
    public var json: JSON {
        [
            "label": JSON(label), "primary": .bool(primary), "poBox": JSON(poBox),
            "extended": JSON(extended), "street": JSON(street), "city": JSON(city),
            "region": JSON(region), "postalCode": JSON(postalCode), "country": JSON(country),
        ]
    }
}

extension StructuredName: JSONRepresentable {
    public var json: JSON {
        [
            "prefix": JSON(prefix), "given": JSON(given), "middle": JSON(middle),
            "family": JSON(family), "suffix": JSON(suffix),
        ]
    }
}

extension ContactSummary: JSONRepresentable {
    public var json: JSON {
        [
            "id": .string(id.rawValue), "name": .string(name), "organization": JSON(organization),
            "emails": JSON(emails), "phones": JSON(phones),
        ]
    }
}

extension Contact: JSONRepresentable {
    public var json: JSON {
        [
            "id": .string(summary.id.rawValue), "uid": JSON(uid), "name": json(.name),
            "structuredName": json(.structuredName), "nickname": json(.nickname),
            "organization": json(.organization), "department": json(.department),
            "subDepartments": json(.subDepartments), "jobTitle": json(.jobTitle),
            "emails": json(.emails), "phones": json(.phones), "addresses": json(.addresses),
            "urls": json(.urls), "birthday": json(.birthday), "dates": JSON(dates),
            "relatedNames": JSON(relatedNames), "note": json(.note), "hasPhoto": .bool(hasPhoto),
            "updated": JSON(updated),
        ]
    }

    /// One of the fields a write can change.
    public func json(_ field: ContactField) -> JSON {
        switch field {
        case .name: .string(summary.name)
        case .structuredName: structuredName.json
        case .nickname: JSON(nickname)
        case .organization: JSON(summary.organization)
        case .department: JSON(department)
        case .subDepartments: JSON(subDepartments)
        case .jobTitle: JSON(jobTitle)
        case .emails: JSON(summary.emails)
        case .phones: JSON(summary.phones)
        case .addresses: JSON(addresses)
        case .urls: JSON(urls)
        case .birthday: JSON(birthday)
        case .note: JSON(note)
        }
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

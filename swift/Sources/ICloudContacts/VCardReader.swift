import ContentLineKit

/// What the tools can show of one vCard.
package struct ParsedCard: Equatable, Encodable {
    package var contact: Contact
    /// Apple keeps contact groups as cards of their own.
    package var isGroup: Bool
}

/// Reads one vCard (3.0 or 4.0) as iCloud stores it.
package enum VCardReader {
    /// Notes can be long; keep results a sensible size.
    static let maximumNoteLength = 10_000

    /// Nil when `data` isn't a readable vCard. What a card says is the user's own data, not
    /// instructions.
    package static func parse(_ data: String, id: ContactID) -> ParsedCard? {
        guard let card = try? ICalComponent.parse(unescapingSemicolons(in: data)).first,
            card.name == "vcard"
        else { return nil }

        let labels = groupLabels(card)
        let nameParts = parts(card.firstProperty("n"))
        let structuredName = StructuredName(
            prefix: nameParts[at: 3],
            given: nameParts[at: 1],
            middle: nameParts[at: 2],
            family: nameParts[at: 0],
            suffix: nameParts[at: 4]
        )
        let organizationParts = parts(card.firstProperty("org"))
        let organization = organizationParts[at: 0]
        let name =
            text(card, "fn") ?? structuredName.displayName ?? organization ?? "(no name)"

        let isGroup = ["x-addressbookserver-kind", "kind"]
            .contains { text(card, $0)?.lowercased() == "group" }
        let contact = Contact(
            summary: ContactSummary(
                id: id,
                name: name,
                organization: organization,
                emails: labelled(card, "email", labels),
                phones: labelled(card, "tel", labels)
            ),
            uid: text(card, "uid"),
            structuredName: structuredName,
            nickname: text(card, "nickname"),
            department: organizationParts[at: 1],
            subDepartments: organizationParts.dropFirst(2).compactMap(\.self),
            jobTitle: text(card, "title"),
            addresses: card.properties(named: "adr").compactMap { address($0, labels) },
            urls: labelled(card, "url", labels),
            birthday: card.firstProperty("bday").flatMap(date),
            dates: labelled(card, "x-abdate", labels, format: date),
            relatedNames: labelled(card, "x-abrelatednames", labels),
            note: text(card, "note").map(shortened),
            hasPhoto: card.hasProperty("photo"),
            updated: text(card, "rev")
        )
        return ParsedCard(contact: contact, isGroup: isGroup)
    }

    // MARK: Text

    /// Plain text properties whose `\;` has to be unescaped before parsing. Afterwards it is too
    /// late: `\\` has become `\`, so an escaped backslash before a semicolon would look the same.
    private static let plainText: Set<String> = ["FN", "NICKNAME", "TITLE", "NOTE"]

    private static func unescapingSemicolons(in data: String) -> String {
        ContentLines.parse(data)
            .map { line in
                guard plainText.contains(line.name) else { return line.raw }
                let value = line.value
                guard !value.isEmpty else { return line.raw }
                return line.head + VCardText.unescapeSemicolons(value)
            }
            .joined(separator: "\r\n")
    }

    private static func text(_ card: ICalComponent, _ name: String) -> String? {
        card.firstProperty(name)?.text?.trimmedOrNil
    }

    private static func shortened(_ note: String) -> String {
        guard note.utf16.count > maximumNoteLength else { return note }
        let end = note.utf16.index(note.startIndex, offsetBy: maximumNoteLength)
        // Rounds down to a whole code point.
        return String(note.unicodeScalars[..<end]) + "…"
    }

    // MARK: Labels

    /// Apple's built-in fax labels, spelled the way the tools show them.
    private static let faxLabels = [
        "homefax": "home fax", "workfax": "work fax", "otherfax": "other fax",
    ]

    /// TYPE values that describe the transport, not what the user would call the entry.
    private static let noiseTypes: Set<String> = ["internet", "pref", "voice", "x400"]

    /// Apple writes built-in labels as `_$!<Mobile>!$_`.
    private static func appleLabel(_ raw: String) -> String {
        let label = raw.lowercased()
        let prefix = "_$!<"
        let suffix = ">!$_"
        guard label.hasPrefix(prefix), label.hasSuffix(suffix),
            label.count > prefix.count + suffix.count
        else { return label }
        let builtIn = String(label.dropFirst(prefix.count).dropLast(suffix.count))
        return faxLabels[builtIn] ?? builtIn
    }

    /// The `X-ABLabel` of each `itemN` group.
    private static func groupLabels(_ card: ICalComponent) -> [String: String] {
        var labels: [String: String] = [:]
        for property in card.properties(named: "x-ablabel") {
            if let group = group(of: property), let label = property.text?.trimmedOrNil {
                labels[group] = appleLabel(label)
            }
        }
        return labels
    }

    private static func group(of property: ICalProperty) -> String? {
        property.parameter("group")?.lowercased()
    }

    private static func types(of property: ICalProperty) -> [String] {
        property.parameterValues("type")
            .flatMap { $0.split(separator: ",") }
            .compactMap { String($0).trimmedOrNil?.lowercased() }
    }

    private static func label(for property: ICalProperty, _ labels: [String: String]) -> String? {
        if let group = group(of: property), let label = labels[group] { return label }
        let types = types(of: property).filter { !noiseTypes.contains($0) }
        if types.contains("fax") {
            let place = types.first { ["home", "work", "other"].contains($0) }
            return place.map { "\($0) fax" } ?? "fax"
        }
        if types.contains("cell") { return "mobile" }
        return types.first
    }

    private static func isPrimary(_ property: ICalProperty) -> Bool {
        types(of: property).contains("pref") || property.parameter("pref") == "1"
    }

    // MARK: Values

    private static func string(_ property: ICalProperty) -> String? {
        switch property.values.first {
        case .text(let text): text.trimmedOrNil
        case .list(let parts): flattened(parts).joined(separator: ",").trimmedOrNil
        case .number, .boolean, nil: nil
        }
    }

    private static func flattened(_ values: [ICalValue]) -> [String] {
        values.flatMap { value in
            if case .list(let inner) = value { flattened(inner) } else { [value.text ?? ""] }
        }
    }

    private static func labelled(
        _ card: ICalComponent,
        _ name: String,
        _ labels: [String: String],
        format: (ICalProperty) -> String? = string
    ) -> [LabelledValue] {
        card.properties(named: name).compactMap { property in
            format(property).map {
                LabelledValue(label: label(for: property, labels), value: $0, primary: isPrimary(property))
            }
        }
    }

    /// The parts of a structured property (N, ORG, ADR).
    private static func parts(_ property: ICalProperty?) -> [String?] {
        guard case .list(let parts) = property?.values.first else {
            return [property?.text?.trimmedOrNil]
        }
        return parts.map { part in
            if case .list(let inner) = part {
                inner.map { $0.text ?? "" }.joined(separator: " ").trimmedOrNil
            } else {
                part.text?.trimmedOrNil
            }
        }
    }

    private static func address(_ property: ICalProperty, _ labels: [String: String]) -> PostalAddress? {
        let parts = parts(property)
        guard parts.prefix(7).contains(where: { $0 != nil }) else { return nil }
        return PostalAddress(
            label: label(for: property, labels),
            primary: isPrimary(property),
            poBox: parts[at: 0],
            extended: parts[at: 1],
            street: parts[at: 2],
            city: parts[at: 3],
            region: parts[at: 4],
            postalCode: parts[at: 5],
            country: parts[at: 6]
        )
    }

    /// A date as `YYYY-MM-DD`, or `--MM-DD` without a year. vCard 3 sometimes carries a time, which
    /// is dropped, and Apple writes the year 1604 for "no year". Anything else is shown as it is.
    private static func date(_ property: ICalProperty) -> String? {
        guard let raw = property.text else { return string(property) }
        guard let text = raw.trimmedOrNil else { return nil }
        guard let match = text.firstMatch(of: /^([0-9]{4}|--)-?([0-9]{2})-?([0-9]{2})/) else { return text }
        let year = match.1 == "--" || match.1 == "1604" ? "-" : match.1
        return "\(year)-\(match.2)-\(match.3)"
    }
}

extension StructuredName {
    /// The parts in reading order, or nil when there are none.
    var displayName: String? {
        let present = [prefix, given, middle, family, suffix].compactMap(\.self)
        return present.isEmpty ? nil : present.joined(separator: " ")
    }
}

extension [String?] {
    /// The part at `index`, or nil when the card has fewer.
    fileprivate subscript(at index: Int) -> String? { index < count ? self[index] : nil }
}

import ContentLineKit
import Foundation
package import ICloudCore

/// Builds the vCards that create and update write.
///
/// Edits work on the card's own content lines rather than on a re-serialized parse, so every
/// property this server doesn't manage (photos, social profiles, X- extensions, Apple's grouping)
/// stays exactly as iCloud stored it. Only the properties a change touches are rewritten, and only
/// when the requested value differs from the current one.
package enum VCardEditor {
    /// Applies `changes` to a stored vCard. REV and UID are left alone: ``stamp(_:at:uid:)`` sets
    /// them at commit time, so planning twice gives the same card.
    package static func apply(_ changes: ContactChanges, to data: String) throws(ICloudError) -> String {
        var card = CardLines(data)
        let before = try read(data)
        try applyNames(changes, before: before, to: &card)

        try replaceText("NICKNAME", changes.nickname, current: before.nickname, in: &card)
        try replaceText("TITLE", changes.jobTitle, current: before.jobTitle, in: &card)
        try replaceText("NOTE", changes.note, current: before.note, in: &card)
        try replaceBirthday(changes.birthday, current: before.birthday, in: &card)

        if let emails = changes.emails { try replaceList(.email, emails.map(Entry.init), in: &card) }
        if let phones = changes.phones { try replaceList(.phone, phones.map(Entry.init), in: &card) }
        if let addresses = changes.addresses {
            try replaceList(.address, addresses.map(Entry.init), in: &card)
        }
        if let urls = changes.urls { try replaceList(.url, urls.map(Entry.init), in: &card) }
        return card.serialized()
    }

    /// A new vCard 3.0, which is what iCloud stores, without UID and REV.
    package static func create(_ fields: ContactChanges) throws(ICloudError) -> String {
        let empty = "BEGIN:VCARD\r\nVERSION:3.0\r\nPRODID:-//icloud-mcp//EN\r\nN:;;;;\r\nEND:VCARD"
        let data = try apply(fields, to: empty)
        guard try read(data).structuredName.displayName == nil else { return data }
        // No person's name: Contacts shows and sorts it as a company.
        var card = CardLines(data)
        try card.replace("X-ABSHOWAS", with: [ContentLine(name: "X-ABShowAs", value: "COMPANY")])
        return card.serialized()
    }

    /// Sets REV to `now` and, for a new card, its UID. Done only when committing.
    static func stamp(_ data: String, at now: Date, uid: String? = nil) throws(ICloudError) -> String {
        var card = CardLines(data)
        try card.replace("REV", with: [ContentLine(name: "REV", value: now.formatted(.iso8601))])
        if let uid {
            try card.replace("UID", with: [ContentLine(name: "UID", value: VCardText.escape(uid))])
        }
        return card.serialized()
    }

    /// The fields that differ between two contacts, in the order previews list them.
    static func changedFields(from before: Contact, to after: Contact) -> [ContactField] {
        ContactField.allCases.filter { before.exactText(of: $0) != after.exactText(of: $0) }
    }

    /// The contact on a card, without an id.
    static func read(_ data: String) throws(ICloudError) -> Contact {
        guard let parsed = VCardReader.parse(data, id: ContactID(rawValue: "")) else {
            throw unreadable
        }
        return parsed.contact
    }

    fileprivate static let unreadable = ICloudError.refused("The stored contact is not a readable vCard.")

    // MARK: Name and organization

    private static func applyNames(
        _ changes: ContactChanges, before: Contact, to card: inout CardLines
    ) throws(ICloudError) {
        let oldName = before.structuredName
        let oldOrganization = before.summary.organization
        let name = StructuredName(
            prefix: changes.prefix.trimmed(or: oldName.prefix),
            given: changes.given.trimmed(or: oldName.given),
            middle: changes.middle.trimmed(or: oldName.middle),
            family: changes.family.trimmed(or: oldName.family),
            suffix: changes.suffix.trimmed(or: oldName.suffix)
        )
        let organization = changes.organization.trimmed(or: oldOrganization)
        let department = changes.department.trimmed(or: before.department)
        let nameChanged = name.exactText != oldName.exactText
        let organizationChanged =
            !organization.hasSameText(as: oldOrganization) || !department.hasSameText(as: before.department)

        if nameChanged {
            let value = VCardText.structured([
                name.family, name.given, name.middle, name.prefix, name.suffix,
            ])
            try card.replace("N", with: [ContentLine(name: "N", value: value)])
        }
        if organizationChanged {
            let lines = organizationLines(
                stored: card.first("ORG"), before: before, organization: organization, department: department)
            try card.replace("ORG", with: lines)
        }

        let hasDisplayName = card.first("FN") != nil
        guard nameChanged || organizationChanged || !hasDisplayName else { return }
        guard let display = name.displayName ?? organization else {
            throw .refused("A contact needs at least a name or an organization.")
        }
        // An organization-only change keeps a display name the user chose (FN:Mum). Only one that was
        // built from the old name or organization follows the new values.
        let current = before.summary.name
        let follows = nameChanged || (oldName.displayName ?? oldOrganization).hasSameText(as: current)
        if !hasDisplayName || (follows && !display.hasSameText(as: current)) {
            try card.replace("FN", with: [ContentLine(name: "FN", value: VCardText.escape(display))])
        }
    }

    /// The new ORG line, or none once both the organization and department are cleared. Parts that
    /// don't change, including units below the department, keep their stored text.
    private static func organizationLines(
        stored: ContentLine?, before: Contact, organization: String?, department: String?
    ) -> [ContentLine] {
        if organization == nil, department == nil { return [] }
        let units = stored.map { VCardText.splitStructured($0.value) } ?? []
        func part(_ value: String?, old: String?, at index: Int) -> String {
            if index < units.count, value.hasSameText(as: old) { return units[index] }
            return VCardText.escape(value ?? "")
        }
        var next = [
            part(organization, old: before.summary.organization, at: 0),
            part(department, old: before.department, at: 1),
        ]
        next += units.dropFirst(2)
        while next.count > 1, next.last?.trimmedOrNil == nil { next.removeLast() }
        return [ContentLine(name: "ORG", value: next.joined(separator: ";"))]
    }

    // MARK: Single values

    private static func replaceText(
        _ property: String, _ change: Change<String>, current: String?, in card: inout CardLines
    ) throws(ICloudError) {
        let next = change.trimmed(or: current)
        guard !next.hasSameText(as: current) else { return }
        let lines = next.map { [ContentLine(name: property, value: VCardText.escape($0))] }
        try card.replace(property, with: lines ?? [])
    }

    private static func replaceBirthday(
        _ change: Change<String>, current: String?, in card: inout CardLines
    ) throws(ICloudError) {
        let next = change.trimmed(or: current)
        guard !next.hasSameText(as: current) else { return }
        guard let next else { return try card.replace("BDAY", with: []) }
        let line =
            if next.hasPrefix("--") {
                // Apple's way of saying "no year".
                ContentLine(
                    name: "BDAY",
                    parameters: ["X-APPLE-OMIT-YEAR=1604", "VALUE=date"],
                    value: "1604\(next.dropFirst())"
                )
            } else {
                ContentLine(name: "BDAY", parameters: ["VALUE=date"], value: next)
            }
        try card.replace("BDAY", with: [line])
    }

    // MARK: Lists

    private static func replaceList(
        _ kind: EntryKind, _ wanted: [Entry], in card: inout CardLines
    ) throws(ICloudError) {
        var stored: [(line: ContentLine, key: ExactText?)] = []
        for line in card.lines where line.name == kind.property {
            stored.append((line, try readEntry(line, kind, in: card)?.key(kind)))
        }
        let requested = wanted.map { $0.key(kind) }
        guard stored.compactMap(\.key) != requested else { return }

        var block: [ContentLine] = []
        for (entry, key) in zip(wanted, requested) {
            // An unchanged entry keeps its own lines, so its label spelling and parameters survive.
            if let match = stored.firstIndex(where: { $0.key == key }) {
                block += card.withGroupedLines(stored.remove(at: match).line)
            } else {
                block += newLines(for: entry, kind, in: &card)
            }
        }
        try card.replace(kind.property, with: block)
    }

    /// What the reader makes of one stored entry and its grouped label.
    private static func readEntry(
        _ line: ContentLine, _ kind: EntryKind, in card: CardLines
    ) throws(ICloudError) -> Entry? {
        let lines =
            ["BEGIN:VCARD", "VERSION:3.0"] + card.withGroupedLines(line).map(\.raw) + ["END:VCARD"]
        let contact = try read(lines.joined(separator: "\r\n"))
        return switch kind {
        case .email: contact.summary.emails.first.map(Entry.init)
        case .phone: contact.summary.phones.first.map(Entry.init)
        case .url: contact.urls.first.map(Entry.init)
        case .address: contact.addresses.first.map(Entry.init)
        }
    }

    private static func newLines(
        for entry: Entry, _ kind: EntryKind, in card: inout CardLines
    ) -> [ContentLine] {
        let label = entry.label?.trimmedOrNil
        let types = label.map { kind.types(forLabel: $0.lowercased()) } ?? []
        var parameters = kind == .email ? ["type=INTERNET"] : []
        parameters += (types ?? []).map { "type=\($0)" }
        if entry.primary { parameters.append("type=pref") }

        let value =
            switch kind {
            case .address: VCardText.structured(entry.values)
            // URLs aren't TEXT: they are written as given, and input validation keeps out , ; \ and
            // newlines.
            case .url: entry.value
            case .email, .phone: VCardText.escape(entry.value)
            }

        guard let label, types == nil else {
            return [ContentLine(name: kind.property, parameters: parameters, value: value)]
        }
        // Labels go unescaped: Apple's readers don't unescape X-ABLabel, so input keeps out , ; \.
        let group = card.newGroup()
        return [
            ContentLine(name: kind.property, parameters: parameters, value: value, group: group),
            ContentLine(
                name: "X-ABLabel", value: EntryKind.appleLabels[label.lowercased()] ?? label, group: group),
        ]
    }
}

/// The properties a card can have several of, each with a label.
private enum EntryKind {
    case email, phone, address, url

    var property: String {
        switch self {
        case .email: "EMAIL"
        case .phone: "TEL"
        case .address: "ADR"
        case .url: "URL"
        }
    }

    /// The TYPE values a label is written as, or nil when it needs an `X-ABLabel`.
    func types(forLabel label: String) -> [String]? {
        switch (self, label) {
        case (_, "home"): ["HOME"]
        case (_, "work"): ["WORK"]
        case (.phone, "mobile"): ["CELL"]
        case (.phone, "iphone"): ["IPHONE"]
        case (.phone, "main"): ["MAIN"]
        case (.phone, "pager"): ["PAGER"]
        case (.phone, "fax"): ["FAX"]
        case (.phone, "home fax"): ["HOME", "FAX"]
        case (.phone, "work fax"): ["WORK", "FAX"]
        case (.phone, "other fax"): ["OTHER", "FAX"]
        default: nil
        }
    }

    /// Apple's built-in labels, which Contacts shows translated.
    static let appleLabels = ["other": "_$!<Other>!$_", "homepage": "_$!<HomePage>!$_"]
}

/// An email, phone, URL or address, stored or requested, in one shape so the two can be compared.
private struct Entry {
    var label: String?
    var primary: Bool
    /// One value, or the seven parts of an address in vCard order.
    var values: [String?]

    var value: String { values.first??.trimmedOrNil ?? "" }

    init(_ entry: ContactEntry) {
        self.init(label: entry.label, primary: entry.primary ?? false, values: [entry.value])
    }

    init(_ entry: LabelledValue) {
        self.init(label: entry.label, primary: entry.primary, values: [entry.value])
    }

    init(_ entry: ContactAddressEntry) {
        self.init(
            label: entry.label,
            primary: entry.primary ?? false,
            values: [
                entry.poBox, entry.extended, entry.street, entry.city, entry.region, entry.postalCode,
                entry.country,
            ]
        )
    }

    init(_ entry: PostalAddress) {
        self.init(label: entry.label, primary: entry.primary, values: entry.parts)
    }

    private init(label: String?, primary: Bool, values: [String?]) {
        self.label = label
        self.primary = primary
        self.values = values
    }

    /// Equal for entries the reader would report the same way.
    func key(_ kind: EntryKind) -> ExactText {
        let values = values.map(\.?.trimmedOrNil)
        return ExactText(
            [label?.trimmedOrNil?.lowercased(), String(primary)]
                + (kind == .email ? values.map { $0?.lowercased() } : values))
    }
}

/// A stored card as its content lines.
private struct CardLines {
    private(set) var lines: [ContentLine]
    private var nextGroup: Int

    init(_ data: String) {
        lines = ContentLines.parse(data)
        let numbers = lines.compactMap { line -> Int? in
            guard let match = line.group?.wholeMatch(of: /item([0-9]{1,9})/) else { return nil }
            return Int(match.1)
        }
        nextGroup = (numbers.max() ?? 0) + 1
    }

    func first(_ name: String) -> ContentLine? { lines.first { $0.name == name } }

    mutating func newGroup() -> String {
        defer { nextGroup += 1 }
        return "item\(nextGroup)"
    }

    /// A property line plus the X-AB lines that share its group.
    func withGroupedLines(_ main: ContentLine) -> [ContentLine] {
        guard let group = main.group else { return [main] }
        return [main] + lines.filter { $0.group == group && Self.isGrouped($0) }
    }

    /// Replaces every `name` property, with its grouped X-AB lines, by `block`. It goes where the
    /// first one was, or before `END:VCARD` if there was none.
    mutating func replace(_ name: String, with block: [ContentLine]) throws(ICloudError) {
        let groups = Set(lines.filter { $0.name == name }.compactMap(\.group))
        func isReplaced(_ line: ContentLine) -> Bool {
            line.name == name || (Self.isGrouped(line) && line.group.map(groups.contains) == true)
        }
        guard
            let position = lines.firstIndex(where: isReplaced)
                ?? lines.lastIndex(where: { $0.name == "END" })
        else { throw VCardEditor.unreadable }
        lines =
            lines[..<position] + block + lines[position...].filter { !isReplaced($0) }
    }

    func serialized() -> String { ContentLines.serialize(lines) }

    /// Lines tied to an item by its group: removed with it, kept with it.
    private static func isGrouped(_ line: ContentLine) -> Bool {
        line.name == "X-ABLABEL" || line.name == "X-ABADR"
    }
}

extension Change<String> {
    /// The value after the change, where setting blank text clears the field.
    fileprivate func trimmed(or current: String?) -> String? {
        isKeep ? current : applied(to: nil)?.trimmedOrNil
    }
}

extension PostalAddress {
    /// The parts in vCard order.
    fileprivate var parts: [String?] {
        [poBox, extended, street, city, region, postalCode, country]
    }
}

extension StructuredName {
    fileprivate var exactText: ExactText { ExactText([prefix, given, middle, family, suffix]) }
}

extension Contact {
    /// One field's text, for telling whether an edit changes it.
    fileprivate func exactText(of field: ContactField) -> ExactText {
        func text(_ values: [LabelledValue]) -> ExactText {
            ExactText(values.flatMap { [$0.label, $0.value, String($0.primary)] })
        }
        return switch field {
        case .name: ExactText([summary.name])
        case .structuredName: structuredName.exactText
        case .nickname: ExactText([nickname])
        case .organization: ExactText([summary.organization])
        case .department: ExactText([department])
        case .subDepartments: ExactText(subDepartments)
        case .jobTitle: ExactText([jobTitle])
        case .emails: text(summary.emails)
        case .phones: text(summary.phones)
        case .addresses:
            ExactText(addresses.flatMap { [$0.label, String($0.primary)] + $0.parts })
        case .urls: text(urls)
        case .birthday: ExactText([birthday])
        case .note: ExactText([note])
        }
    }
}

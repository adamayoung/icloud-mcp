import ContentLineKit
import Foundation

/// Matching contacts to a search, done here because iCloud ignores parts of CardDAV filters.
enum ContactMatching {
    /// Whether every word of `query` appears in the contact's names, organization, emails or phone
    /// numbers, ignoring case and accents. Words are split on spaces and commas ("Doe, Jane").
    /// Phone numbers also match on digits alone, ignoring spaces, punctuation and whether the number
    /// is written with a country code or a leading 0.
    static func matches(_ contact: Contact, query: String) -> Bool {
        let phones = contact.summary.phones.map { digits($0.value) }

        // A whole phone number, e.g. "+44 7700 900123": its parts ("+44") needn't match on their own.
        let whole = digits(query)
        if whole.utf8.count >= 7, query.unicodeScalars.allSatisfy(isPhoneScalar) {
            return phones.contains { phone($0, contains: whole) }
        }

        let name = contact.structuredName
        let texts: [String?] =
            [
                contact.summary.name, name.prefix, name.given, name.middle, name.family, name.suffix,
                contact.nickname, contact.summary.organization, contact.department, contact.jobTitle,
            ] + contact.summary.emails.map(\.value) + contact.summary.phones.map(\.value)
        let haystack = folded(texts.compactMap(\.self).joined(separator: "\n"))

        return folded(query).unicodeScalars
            .split { $0.isJavaScriptWhitespace || $0 == "," || $0 == ";" }
            .allSatisfy { scalars in
                let word = String(scalars)
                // By code unit: a word may end in the middle of what Swift calls one character.
                if haystack.utf8.contains(word.utf8) { return true }
                let wanted = digits(word)
                return wanted.utf8.count >= 3 && phones.contains { phone($0, contains: wanted) }
            }
    }

    /// Whether two phone numbers are the same, however each is written.
    static func isSamePhone(_ first: String, _ second: String) -> Bool {
        let first = significant(digits(first))
        let second = significant(digits(second))
        guard first.utf8.count >= 7, second.utf8.count >= 7 else { return false }
        return first.hasSuffix(second) || second.hasSuffix(first)
    }

    /// Existing contacts a new one might duplicate: same name, email or phone number.
    static func possibleDuplicates(of contact: Contact, in existing: [Contact]) -> [PossibleDuplicate] {
        let name = contact.summary.name.lowercased()
        let emails = Set(contact.summary.emails.map { $0.value.lowercased() })
        let phones = contact.summary.phones
        return
            existing
            .filter { other in
                other.summary.name.lowercased() == name
                    || other.summary.emails.contains { emails.contains($0.value.lowercased()) }
                    || other.summary.phones.contains { phone in
                        phones.contains { isSamePhone($0.value, phone.value) }
                    }
            }
            .sorted { order($0.summary.id.rawValue, $1.summary.id.rawValue) == .orderedAscending }
            .prefix(10)
            .map { PossibleDuplicate(id: $0.summary.id, name: $0.summary.name) }
    }

    /// Contacts by name, then id, the way a person would sort them (accents and case last).
    static func sorted(_ contacts: [Contact]) -> [Contact] {
        contacts.sorted { left, right in
            switch order(left.summary.name, right.summary.name) {
            case .orderedAscending: true
            case .orderedDescending: false
            case .orderedSame:
                order(left.summary.id.rawValue, right.summary.id.rawValue) == .orderedAscending
            }
        }
    }

    static func order(_ left: String, _ right: String) -> ComparisonResult {
        left.compare(right, locale: Locale(identifier: "en_US"))
    }

    /// Text as search compares it: lower case without accents, so "jose" finds "José".
    static func folded(_ text: String) -> String {
        var out = String.UnicodeScalarView()
        for scalar in text.decomposedStringWithCompatibilityMapping.unicodeScalars {
            switch scalar.properties.generalCategory {
            case .nonspacingMark, .spacingMark, .enclosingMark: continue
            default: out.append(scalar)
            }
        }
        return String(out).lowercased()
    }

    // MARK: Phone numbers

    private static func isPhoneScalar(_ scalar: Unicode.Scalar) -> Bool {
        ("0"..."9").contains(scalar) || "+().-/#*".unicodeScalars.contains(scalar)
            || scalar.isJavaScriptWhitespace
    }

    private static func digits(_ text: String) -> String {
        String(String.UnicodeScalarView(text.unicodeScalars.filter { ("0"..."9").contains($0) }))
    }

    /// Without the leading 0 of a national number (07700 900123 becomes 7700900123).
    private static func significant(_ digits: String) -> String {
        String(digits.drop { $0 == "0" })
    }

    /// Whether the digits `wanted` find the stored number. The same number is written with a country
    /// code (+44 7700 900123) or nationally (07700 900123), so a leading 0 on either is ignored.
    private static func phone(_ stored: String, contains wanted: String) -> Bool {
        if stored.contains(wanted) { return true }
        let significantWanted = significant(wanted)
        if significantWanted.utf8.count >= 3, stored.contains(significantWanted) { return true }
        let significantStored = significant(stored)
        return significantStored.utf8.count >= 7 && wanted.hasSuffix(significantStored)
    }
}

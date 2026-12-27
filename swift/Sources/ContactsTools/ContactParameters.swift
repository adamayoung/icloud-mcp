import Foundation
import ICloudContacts
import MCPToolKit

/// The arguments of the contacts tools.
enum ContactParameters {
    static let query = Parameter.required(
        "query", .string(min: 1, max: 200, trimmed: true),
        "Words to look for, e.g. \"jane acme\" or \"07700 900123\".")
    static let limit = Parameter.defaulted(
        "limit", .integer(1...100), 25, "Maximum contacts to return (default 25).")
    static let contactID = Parameter.required(
        "contactId", .string(min: 3, max: 600), "The contact id from contacts_search_contacts.")

    /// The fields of a new contact.
    static let newFields: [any ToolParameter] = fields { Parameter.optional($0, $1) }

    /// The fields an update can change: left out keeps the current value, null clears it.
    static let changedFields: [any ToolParameter] = fields { Parameter.clearable($0, $1) }

    /// - Parameter single: Makes the parameter for a field with one value.
    private static func fields(
        _ single: (String, SchemaType<String>) -> any ToolParameter
    ) -> [any ToolParameter] {
        [
            single("prefix", part(50, "Name prefix, e.g. \"Dr\".")),
            single("given", part(100, "First name.")),
            single("middle", part(100, "Middle name.")),
            single("family", part(100, "Last name.")),
            single("suffix", part(50, "Name suffix, e.g. \"Jr\".")),
            single("nickname", text(100, "Nickname.")),
            single("organization", part(200, "Company or organization.")),
            single(
                "department",
                part(
                    200, "Department. Units below it (subDepartments) are kept unless both are cleared.")),
            single("jobTitle", text(200, "Job title.")),
            entries("emails", "Email addresses.", .email(max: 254).described("Email address.")),
            entries("phones", "Phone numbers.", phone),
            addresses,
            entries("urls", "Web addresses.", webAddress),
            single("birthday", birthday),
            single("note", note),
        ]
    }

    // MARK: Text

    /// Text on one line. No control characters, so a value can't smuggle in vCard lines.
    private static func text(_ max: Int, _ description: String) -> SchemaType<String> {
        .string(
            max: max, trimmed: true, pattern: #"^\P{Cc}*$"#,
            message: "Must not contain control characters"
        ).described(description)
    }

    /// Parts of N, ORG and ADR: semicolons separate the parts and Apple's readers don't unescape them.
    private static func part(_ max: Int, _ description: String) -> SchemaType<String> {
        withoutSemicolons(text(max, description))
    }

    private static func withoutSemicolons(_ type: SchemaType<String>) -> SchemaType<String> {
        type.refined(#"Must not contain ";""#) { !$0.utf8.contains(UInt8(ascii: ";")) }
    }

    /// Any text except control characters other than line breaks and tabs.
    private static let severalLines = #"^(?:\P{Cc}|[\t\n\r])*$"#

    private static let note = SchemaType.string(
        max: 10_000, pattern: severalLines,
        message: "Must not contain control characters other than newlines and tabs"
    ).described("Note (may span lines).")

    private static let birthday = SchemaType.string(
        pattern: #"^(\d{4}-\d{2}-\d{2}|--\d{2}-\d{2})$"#,
        message: "Use YYYY-MM-DD, or --MM-DD without a year"
    )
    .refined("Not a real date", isRealDate)
    .described("Birthday as YYYY-MM-DD, or --MM-DD when the year is unknown.")

    /// Whether `YYYY-MM-DD`, or `--MM-DD` in a leap year, is a day that exists.
    private static func isRealDate(_ text: String) -> Bool {
        let full = text.hasPrefix("--") ? "2000\(text.dropFirst())" : text
        let numbers = full.split(separator: "-").compactMap { Int($0) }
        guard numbers.count == 3, (1...12).contains(numbers[1]) else { return false }
        let year = numbers[0]
        let isLeap = year.isMultiple(of: 4) && (!year.isMultiple(of: 100) || year.isMultiple(of: 400))
        let days = [31, isLeap ? 29 : 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31]
        return (1...days[numbers[1] - 1]).contains(numbers[2])
    }

    // MARK: Lists

    private static let label = Parameter.optional(
        "label",
        .string(
            min: 1, max: 50, trimmed: true, pattern: #"^[^\p{Cc},;\\]*$"#,
            message: #"Must not contain control characters , ; or \"#),
        "home, work, mobile (phones), iphone, main, pager, fax, home fax, work fax, other fax, "
            + "homepage (URLs), other, or any custom label. Leave out for none.")

    private static let primary = Parameter.optional(
        "primary", .boolean, "Mark as the preferred entry of its kind.")

    private static func entries(
        _ name: String, _ description: String, _ value: SchemaType<String>
    ) -> any ToolParameter {
        Parameter.optional(
            name,
            .array(of: .object([label, Parameter.required("value", value), primary]), max: 20),
            "\(description) Replaces the whole list; [] removes them all.")
    }

    private static let phone = SchemaType.string(
        min: 1, max: 50, trimmed: true, pattern: "^[0-9A-Za-z +().#*/-]+$",
        message: "Digits, spaces and + ( ) . # * / - only"
    ).described("Phone number, e.g. \"+44 7700 900123\".")

    private static let webAddress = SchemaType.string(max: 2000, trimmed: true, format: "uri")
        .refined("Invalid URL") { text in
            guard let url = URL(string: text), let host = url.host(percentEncoded: false) else {
                return false
            }
            return ["http", "https"].contains(url.scheme?.lowercased()) && !host.isEmpty
        }
        .refined(#"Must not contain , ; \ or spaces"#) { !$0.contains(/[,;\\\s]/) }
        .described("Web address (http or https).")

    private static let addresses = Parameter.optional(
        "addresses",
        .array(
            of: .object([
                label,
                primary,
                Parameter.optional("poBox", part(100, "PO box.")),
                Parameter.optional("extended", part(200, "Extended address (flat, building).")),
                Parameter.optional("street", street),
                Parameter.optional("city", part(100, "City.")),
                Parameter.optional("region", part(100, "County, state or region.")),
                Parameter.optional("postalCode", part(30, "Postcode or ZIP.")),
                Parameter.optional("country", part(100, "Country.")),
            ]),
            max: 10),
        "Postal addresses. Replaces the whole list; [] removes them all.")

    private static let street = withoutSemicolons(
        .string(
            max: 300, trimmed: true, pattern: severalLines,
            message: "Must not contain control characters other than newlines")
    ).described("Street; may span lines.")
}

import Foundation

extension SchemaType where Value == String {
    /// An IANA time zone name, such as `Europe/London`, in any case. The value a tool reads has the
    /// name's proper case, because Foundation finds zones by that only.
    public static var timeZone: SchemaType {
        .string()
            .refined("Must be an IANA time zone such as Europe/London") { ianaName($0) != nil }
            .map { ianaName($0) ?? $0 }
    }

    private static func ianaName(_ name: String) -> String? {
        // Foundation also takes offsets such as "GMT+5", which are not zone names.
        if TimeZone(identifier: name) != nil, !name.hasPrefix("GMT") || name == "GMT" { return name }
        if ["utc", "gmt"].contains(name.lowercased()) { return name.uppercased() }
        return TimeZone.knownTimeZoneIdentifiers.first { $0.lowercased() == name.lowercased() }
    }
}

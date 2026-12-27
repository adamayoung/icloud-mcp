// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at http://mozilla.org/MPL/2.0/.
//
// Ported from ical.js 2.2.1 (https://github.com/kewisch/ical.js).
// Portions Copyright (C) Philipp Kewisch

/// Converts one value between how a file writes it and how ical.js holds it (jCal, RFC 7265):
/// `20261203T090000Z` is held as `2026-12-03T09:00:00Z`.
///
/// ical.js cuts dates up by position without checking them, so a malformed one is changed rather
/// than refused. These do the same, and the date types refuse it when someone reads it.
enum ValueCodec {
    static func decode(
        _ value: UTF16Text, type: String, format: DesignSet.Format, structured: Bool
    ) throws(ICalParseError) -> ICalValue {
        switch (type, format) {
        case ("boolean", _): return .boolean(value == "TRUE")
        case ("float", _):
            return .number(JavaScriptNumber.parseFloat(value.string) ?? 0)
        case ("integer", _):
            return .number(JavaScriptNumber.parseInt(value.string) ?? 0)
        case ("text", _), ("uri", .vCard4):
            let unescapesSemicolon = structured || format == .iCalendar
            return .text(unescape(value, semicolon: unescapesSemicolon))
        case ("vcard", .vCard3): return .text(unescape(value, semicolon: true))
        case ("utc-offset", .vCard3): return .text(value.slice(0, 7).string)
        case ("utc-offset", _): return .text(decodeOffset(value).string)
        case ("date", .iCalendar): return .text(decodeDate(value).string)
        case ("date-time", .iCalendar), ("timestamp", .vCard4):
            return .text(decodeDateTime(value).string)
        case ("period", .iCalendar): return .text(try decodePeriod(value))
        case ("recur", .iCalendar): return .text(try RecurrenceText.normalize(value.string))
        case ("time", .iCalendar), ("time", .vCard3): return .text(decodeTime(value).string)
        case ("date", _): return .text(decodeVCardDate(value).string)
        case ("time", .vCard4): return .text(decodeVCardTime(value).string)
        case ("date-time", _), ("date-and-or-time", .vCard4):
            return .text(decodeVCardDateTime(value).string)
        case ("phone-number", .vCard3), ("phone-number", .vCard4):
            return .text(UTF16Text(units: value.units.filter { $0 != 0x5C }[...]).string)
        default: return .text(value.string)
        }
    }

    static func encode(
        _ value: ICalValue, type: String, format: DesignSet.Format, structured: Bool
    ) -> String {
        let text: String
        switch value {
        case .boolean(let flag): return flag ? "TRUE" : "FALSE"
        case .number(let number): return JavaScriptNumber.format(number)
        case .list(let parts):
            return parts.map { encode($0, type: type, format: format, structured: structured) }
                .joined(separator: ",")
        case .text(let string): text = string
        }
        switch (type, format) {
        case ("text", _), ("uri", .vCard4):
            return escape(text, semicolon: structured || format == .iCalendar)
        case ("vcard", .vCard3): return escape(text, semicolon: true)
        case ("utc-offset", .vCard3): return UTF16Text(text).slice(0, 7).string
        case ("utc-offset", _): return encodeOffset(UTF16Text(text)).string
        case ("date", .iCalendar): return encodeDate(UTF16Text(text)).string
        case ("date-time", .iCalendar), ("timestamp", .vCard4):
            return encodeDateTime(UTF16Text(text)).string
        case ("period", .iCalendar): return encodePeriod(text)
        case ("time", .iCalendar), ("time", .vCard3): return encodeTime(UTF16Text(text)).string
        case ("date", _): return encodeVCardDate(UTF16Text(text)).string
        case ("time", .vCard4): return encodeVCardTime(UTF16Text(text)).string
        case ("date-time", _), ("date-and-or-time", .vCard4):
            return encodeVCardDateTime(UTF16Text(text)).string
        case ("phone-number", .vCard3), ("phone-number", .vCard4):
            return text.unicodeScalars.reduce(into: "") { out, scalar in
                if scalar == "," || scalar == ";" { out += "\\" }
                out.unicodeScalars.append(scalar)
            }
        default: return text
        }
    }

    // MARK: Text

    private static func unescape(_ value: UTF16Text, semicolon: Bool) -> String {
        guard value.contains("\\") else { return value.string }
        var out: [UInt16] = []
        out.reserveCapacity(value.count)
        var index = 0
        while let unit = value[index] {
            index += 1
            guard unit == 0x5C, let next = value[index] else {
                out.append(unit)
                continue
            }
            switch Unicode.Scalar(next) {
            case "\\", ",": out.append(next)
            case "n", "N": out.append(0x0A)
            case ";" where semicolon: out.append(next)
            default:
                out.append(unit)
                continue
            }
            index += 1
        }
        return String(decoding: out, as: UTF16.self)
    }

    /// A carriage return is left as it is, as ical.js does: only newlines become `\n`.
    private static func escape(_ text: String, semicolon: Bool) -> String {
        var out = String.UnicodeScalarView()
        for scalar in text.unicodeScalars {
            switch scalar {
            case "\n":
                out.append("\\")
                out.append("n")
                continue
            case "\\", ",": out.append("\\")
            case ";" where semicolon: out.append("\\")
            default: break
            }
            out.append(scalar)
        }
        return String(out)
    }

    // MARK: iCalendar dates and times

    static func decodeDate(_ value: UTF16Text) -> UTF16Text {
        value.slice(0, 4) + "-" + value.slice(4, 6) + "-" + value.slice(6, 8)
    }

    static func encodeDate(_ value: UTF16Text) -> UTF16Text {
        if value.count == 10 { return value.slice(0, 4) + value.slice(5, 7) + value.slice(8, 10) }
        return value.count >= 19 ? encodeDateTime(value) : value
    }

    static func decodeDateTime(_ value: UTF16Text) -> UTF16Text {
        let time = value.slice(9, 11) + ":" + value.slice(11, 13) + ":" + value.slice(13, 15)
        return decodeDate(value) + "T" + time + (value[15] == "Z" ? "Z" : "")
    }

    static func encodeDateTime(_ value: UTF16Text) -> UTF16Text {
        guard value.count >= 19 else { return value }
        let date = value.slice(0, 4) + value.slice(5, 7) + value.slice(8, 13)
        return date + value.slice(14, 16) + value.slice(17, 19) + (value[19] == "Z" ? "Z" : "")
    }

    private static func decodeTime(_ value: UTF16Text) -> UTF16Text {
        guard value.count >= 6 else { return value }
        let time = value.slice(0, 2) + ":" + value.slice(2, 4) + ":" + value.slice(4, 6)
        return time + (value[6] == "Z" ? "Z" : "")
    }

    private static func encodeTime(_ value: UTF16Text) -> UTF16Text {
        guard value.count >= 8 else { return value }
        let time = value.slice(0, 2) + value.slice(3, 5) + value.slice(6, 8)
        return time + (value[8] == "Z" ? "Z" : "")
    }

    private static func decodeOffset(_ value: UTF16Text) -> UTF16Text {
        let minutes = value.slice(0, 3) + ":" + value.slice(3, 5)
        return value.count < 6 ? minutes : minutes + ":" + value.slice(5, 7)
    }

    private static func encodeOffset(_ value: UTF16Text) -> UTF16Text {
        let minutes = value.slice(0, 3) + value.slice(4, 6)
        return value.count < 7 ? minutes : minutes + value.slice(7, 9)
    }

    private static func decodePeriod(_ value: UTF16Text) throws(ICalParseError) -> String {
        let parts = splitPeriod(value)
        guard parts.count > 1 else { throw .invalidValue }
        return
            ([decodeDateTime(parts[0])] + [isDuration(parts[1]) ? parts[1] : decodeDateTime(parts[1])]
            + parts[2...]).map(\.string).joined(separator: "/")
    }

    private static func encodePeriod(_ text: String) -> String {
        let parts = splitPeriod(UTF16Text(text))
        guard parts.count > 1 else { return encodeDateTime(parts[0]).string }
        return
            ([encodeDateTime(parts[0])] + [isDuration(parts[1]) ? parts[1] : encodeDateTime(parts[1])]
            + parts[2...]).map(\.string).joined(separator: "/")
    }

    private static func splitPeriod(_ value: UTF16Text) -> [UTF16Text] {
        value.units.split(separator: 0x2F, omittingEmptySubsequences: false)
            .map(UTF16Text.init(units:))
    }

    private static func isDuration(_ value: UTF16Text) -> Bool {
        value[0] == "P" || value[1] == "P"
    }

    // MARK: vCard dates and times

    private static func decodeVCardDate(_ value: UTF16Text) -> UTF16Text {
        if value.count == 8 { return decodeDate(value) }
        guard value[0] == "-", value.count == 6 else { return value }
        return value.slice(0, 4) + "-" + value.slice(4)
    }

    private static func encodeVCardDate(_ value: UTF16Text) -> UTF16Text {
        if value.count == 10 { return encodeDate(value) }
        guard value[0] == "-", value.count == 7 else { return value }
        return value.slice(0, 4) + value.slice(5)
    }

    private static func splitZone(
        _ value: UTF16Text, zoneLength: Int
    ) -> (time: UTF16Text, zone: UTF16Text) {
        let last = value.count - 1
        if value[last] == "Z" { return (value.slice(0, last), "Z") }
        let sign = value.count - zoneLength
        if value.count > 6, value[sign] == "-" || value[sign] == "+" {
            return (value.slice(0, sign), value.slice(sign))
        }
        return (value, "")
    }

    private static func decodeVCardTime(_ value: UTF16Text) -> UTF16Text {
        var (time, zone) = splitZone(value, zoneLength: 5)
        if time.count == 6 {
            time = time.slice(0, 2) + ":" + time.slice(2, 4) + ":" + time.slice(4, 6)
        } else if time.count == 4, !(time[0] == "-") {
            time = time.slice(0, 2) + ":" + time.slice(2, 4)
        } else if time.count == 5 {
            time = time.slice(0, 3) + ":" + time.slice(3, 5)
        }
        if zone.count == 5 { zone = zone.slice(0, 3) + ":" + zone.slice(3) }
        return time + zone
    }

    private static func encodeVCardTime(_ value: UTF16Text) -> UTF16Text {
        var (time, zone) = splitZone(value, zoneLength: 6)
        if time.count == 8 {
            time = time.slice(0, 2) + time.slice(3, 5) + time.slice(6, 8)
        } else if time.count == 5, !(time[0] == "-") {
            time = time.slice(0, 2) + time.slice(3, 5)
        } else if time.count == 6 {
            time = time.slice(0, 3) + time.slice(4, 6)
        }
        if zone.count == 6 { zone = zone.slice(0, 3) + zone.slice(4) }
        return time + zone
    }

    private static func decodeVCardDateTime(_ value: UTF16Text) -> UTF16Text {
        let (date, time) = splitAtT(value)
        return (date.isEmpty ? "" : decodeVCardDate(date))
            + (time.isEmpty ? "" : "T" + decodeVCardTime(time))
    }

    private static func encodeVCardDateTime(_ value: UTF16Text) -> UTF16Text {
        let (date, time) = splitAtT(value)
        return encodeVCardDate(date) + (time.isEmpty ? "" : "T" + encodeVCardTime(time))
    }

    /// The text before the first `T`, and between it and any second one.
    private static func splitAtT(_ value: UTF16Text) -> (UTF16Text, UTF16Text) {
        guard let first = value.firstIndex(of: "T") else { return (value, "") }
        let second = value.firstIndex(of: "T", from: first + 1) ?? value.count
        return (value.slice(0, first), value.slice(first + 1, second))
    }
}

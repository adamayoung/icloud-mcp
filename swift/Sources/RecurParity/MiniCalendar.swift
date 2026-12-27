/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at http://mozilla.org/MPL/2.0/.
 * Portions Copyright (C) Philipp Kewisch */

// The line and parameter splitting is ported from ical.js 2.2.1, lib/ical/parse.js.

import ICalRecurrence

/// A small stand-in for `ICAL.parse` and the lazy value decoding of ical.js, enough to read the
/// VEVENTs and VTIMEZONEs of a `recur.series` case. Test-only. It will give way to ContentLineKit
/// and the glue in ICloudCalendar; until then it lets the recurrence engine be compared with
/// ical.js on whole files.
struct MiniProperty {
    var name: String
    var parameters: [String: String]
    /// The resolved value type in lower case.
    var type: String
    /// The text after the colon, split for multi-valued properties.
    var values: [String]
}

struct MiniComponent {
    var name: String
    var properties: [MiniProperty] = []
    var components: [MiniComponent] = []

    func first(_ name: String) -> MiniProperty? {
        properties.first { $0.name == name }
    }

    func all(_ name: String) -> [MiniProperty] {
        properties.filter { $0.name == name }
    }
}

struct ParseError: Error {
    var message: String
    init(_ message: String) { self.message = message }
}

enum MiniCalendar {
    private static let defaultTypes: [String: String] = [
        "dtstart": "date-time", "dtend": "date-time", "due": "date-time", "recurrence-id": "date-time",
        "exdate": "date-time", "rdate": "date-time", "rrule": "recur", "exrule": "recur",
        "duration": "duration", "trigger": "duration", "tzoffsetfrom": "utc-offset",
        "tzoffsetto": "utc-offset", "freebusy": "period", "summary": "text", "tzid": "text",
        "completed": "date-time", "created": "date-time", "dtstamp": "date-time",
        "last-modified": "date-time", "uid": "text", "description": "text", "location": "text",
    ]
    private static let multiValued: Set<String> = ["exdate", "rdate", "freebusy", "categories", "resources"]

    /// `ICAL.parse`, for a file with exactly one top-level component.
    static func parse(_ input: String) throws -> MiniComponent {
        var roots: [MiniComponent] = []
        var stack: [MiniComponent] = []
        for line in try eachLine(input) {
            let (name, params, value, hadParams) = try splitLine(line)
            if !hadParams && name == "begin" {
                stack.append(MiniComponent(name: value.lowercased()))
                continue
            }
            if !hadParams && name == "end" {
                guard let done = stack.popLast() else { throw ParseError("END without BEGIN") }
                if stack.isEmpty {
                    roots.append(done)
                } else {
                    stack[stack.count - 1].components.append(done)
                }
                continue
            }
            guard !stack.isEmpty else { throw ParseError("a property outside any component") }
            stack[stack.count - 1].properties.append(try property(name, params, value))
        }
        if !stack.isEmpty {
            throw ParseError("invalid ical body. component began but did not end")
        }
        guard roots.count == 1 else { throw ParseError("expected one top-level component") }
        return roots[0]
    }

    private static func property(_ name: String, _ parameters: [String: String], _ value: String) throws
        -> MiniProperty
    {
        var params = parameters
        var type: String?
        if name == "rdate" && !value.isEmpty {
            type = value.contains("/") ? "period" : (value.contains("T") ? "date-time" : "date")
        }
        if type == nil {
            type = params["value"].map { $0.lowercased() } ?? defaultTypes[name] ?? "unknown"
        }
        params["value"] = nil
        let resolved = type ?? "unknown"
        let values = multiValued.contains(name) ? splitUnescaped(value, ",") : [value]

        // What ical.js converts while parsing, and so rejects the whole file for.
        for value in values {
            if resolved == "recur" {
                try checkRuleAtParseTime(value)
            } else if resolved == "period" && !value.unicodeScalars.contains("/") {
                throw ParseError("a period without a slash")
            }
        }
        return MiniProperty(name: name, parameters: params, type: resolved, values: values)
    }

    /// ical.js checks everything in a rule while parsing except whether UNTIL is a real date, which
    /// it finds out when the rule is first used.
    private static func checkRuleAtParseTime(_ text: String) throws {
        if (try? ICalRecurrenceRule(icalendar: text)) != nil { return }
        let withoutUntil = text.unicodeScalars.split(separator: ";", omittingEmptySubsequences: false)
            .map { String(String.UnicodeScalarView($0)) }
            .filter { !($0.uppercased().hasPrefix("UNTIL=")) }
            .joined(separator: ";")
        _ = try ICalRecurrenceRule(icalendar: withoutUntil)
    }

    private static func splitUnescaped(_ buffer: String, _ delim: Unicode.Scalar) -> [String] {
        var result: [String] = []
        var current = String.UnicodeScalarView()
        var previous: Unicode.Scalar?
        for scalar in buffer.unicodeScalars {
            if scalar == delim && previous != "\\" {
                result.append(String(current))
                current = String.UnicodeScalarView()
            } else {
                current.append(scalar)
            }
            previous = scalar
        }
        result.append(String(current))
        return result
    }

    /// `parse._eachLine`: unfolds and yields the content lines.
    private static func eachLine(_ input: String) throws -> [String] {
        let buffer = Array(input.utf16)
        let len = buffer.count
        guard var lastPos = buffer.firstIndex(where: { $0 != 0x20 && $0 != 0x09 }) else {
            throw ParseError("empty input")
        }
        var lines: [String] = []
        var line: [UInt16]?
        var pos = lastPos
        repeat {
            var newlineOffset: Int
            if let newline = buffer[lastPos...].firstIndex(of: 0x0A) {
                pos = newline + 1
                newlineOffset = pos > 1 && buffer[pos - 2] == 0x0D ? 2 : 1
            } else {
                pos = len
                newlineOffset = 0
            }
            let firstChar: UInt16? = lastPos < len ? buffer[lastPos] : nil
            let end = max(pos - newlineOffset, 0)
            if firstChar == 0x20 || firstChar == 0x09 {
                let from = min(lastPos + 1, end)
                line = (line ?? Array("undefined".utf16)) + buffer[from..<end]
            } else {
                if let line, !line.isEmpty {
                    lines.append(String(decoding: line, as: UTF16.self))
                }
                let from = min(lastPos, end)
                line = Array(buffer[from..<end])
            }
            lastPos = pos
        } while pos != len
        let last = jsTrim(String(decoding: line ?? [], as: UTF16.self))
        if !last.isEmpty {
            lines.append(last)
        }
        return lines
    }

    private static func jsTrim(_ text: String) -> String {
        let scalars = text.unicodeScalars
        func isSpace(_ scalar: Unicode.Scalar) -> Bool {
            switch scalar.value {
            case 0x09...0x0D, 0x20, 0xA0, 0x1680, 0x2000...0x200A, 0x2028, 0x2029, 0x202F, 0x205F, 0x3000,
                0xFEFF:
                true
            default: false
            }
        }
        let trimmed = scalars.drop(while: isSpace).reversed().drop(while: isSpace).reversed()
        return String(String.UnicodeScalarView(trimmed))
    }

    /// `parse._handleContentLine` up to the name, parameters and value.
    private static func splitLine(_ text: String) throws -> (String, [String: String], String, Bool) {
        let line = Array(text.utf16)
        func str(_ from: Int, _ to: Int) -> String {
            let lower = max(0, min(from, line.count))
            let upper = max(lower, min(to, line.count))
            return String(decoding: line[lower..<upper], as: UTF16.self)
        }
        func indexOf(_ char: UInt16, _ from: Int) -> Int {
            var i = max(from, 0)
            while i < line.count {
                if line[i] == char { return i }
                i += 1
            }
            return -1
        }
        let colon: UInt16 = 0x3A
        let semicolon: UInt16 = 0x3B
        let equals: UInt16 = 0x3D
        let quote: UInt16 = 0x22

        let valuePos = indexOf(colon, 0)
        var paramPos = indexOf(semicolon, 0)
        if paramPos != -1 && valuePos != -1 && paramPos > valuePos {
            paramPos = -1
        }

        if paramPos == -1 {
            guard valuePos != -1 else { throw ParseError("invalid line (no token \";\" or \":\")") }
            return (str(0, valuePos).lowercased(), [:], str(valuePos + 1, line.count), false)
        }

        let name = str(0, paramPos).lowercased()
        // parse._parseParameters on line.slice(paramPos), with positions kept in the whole line.
        var params: [String: String] = [:]
        var lastParam = paramPos
        var pos: Int? = paramPos
        var lastValue = ""
        var lastValuePos = -1
        while let current = pos {
            let found = indexOf(equals, current + 1)
            if found == -1 { break }
            pos = found
            let paramName = str(lastParam + 1, found)
            if paramName.isEmpty { throw ParseError("Empty parameter name") }
            let lcname = paramName.lowercased()
            var value: String
            var valueStart: Int
            if found + 1 < line.count && line[found + 1] == quote {
                valueStart = found + 2
                let close = indexOf(quote, valueStart)
                if close == -1 { throw ParseError("invalid line (no matching double quote)") }
                value = str(valueStart, close)
                lastParam = indexOf(semicolon, close)
                let propValuePos = indexOf(colon, close)
                pos = close
                if lastParam == -1 || (propValuePos != -1 && lastParam > propValuePos) {
                    pos = nil
                }
            } else {
                valueStart = found + 1
                var nextPos = indexOf(semicolon, valueStart)
                let propValuePos = indexOf(colon, valueStart)
                if propValuePos != -1 && nextPos > propValuePos {
                    nextPos = propValuePos
                    pos = nil
                } else if nextPos == -1 {
                    nextPos = propValuePos == -1 ? line.count : propValuePos
                    pos = nil
                } else {
                    lastParam = nextPos
                    pos = nextPos
                }
                value = str(valueStart, nextPos)
            }
            let lengthBefore = value.utf16.count
            value = rfc6868(value)
            valueStart += lengthBefore - value.utf16.count
            params[lcname] = value
            lastValue = value
            lastValuePos = valueStart
        }
        if lastValuePos == -1 { throw ParseError("Invalid parameters") }
        let lastParamIndex = lastValue.utf16.count + lastValuePos
        let valueColon = indexOf(colon, lastParamIndex)
        if valueColon == -1 { throw ParseError("Missing parameter value") }
        return (name, params, str(valueColon + 1, line.count), true)
    }

    private static func rfc6868(_ value: String) -> String {
        var result = String.UnicodeScalarView()
        var iterator = value.unicodeScalars.makeIterator()
        var pending: Unicode.Scalar?
        while let scalar = pending ?? iterator.next() {
            pending = nil
            if scalar == "^", let next = iterator.next() {
                switch next {
                case "'": result.append("\"")
                case "n": result.append("\n")
                case "^": result.append("^")
                default:
                    result.append(scalar)
                    pending = next
                }
            } else {
                result.append(scalar)
            }
        }
        return String(result)
    }

    /// The text value type's unescaping.
    static func unescapeText(_ value: String) -> String {
        var result = String.UnicodeScalarView()
        var iterator = value.unicodeScalars.makeIterator()
        while let scalar = iterator.next() {
            if scalar == "\\" {
                guard let next = iterator.next() else {
                    result.append(scalar)
                    break
                }
                switch next {
                case "\\", ";", ",": result.append(next)
                case "n", "N": result.append("\n")
                default:
                    result.append(scalar)
                    result.append(next)
                }
            } else {
                result.append(scalar)
            }
        }
        return String(result)
    }
}

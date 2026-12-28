// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at http://mozilla.org/MPL/2.0/.
//
// Ported from ical.js 2.2.1 (https://github.com/kewisch/ical.js).
// Portions Copyright (C) Philipp Kewisch

/// Why a document couldn't be read. Says nothing about its content, which is personal data.
public enum ICalParseError: Error, Sendable, Hashable {
    /// A line with no `:` where one is needed, or with broken parameters.
    case invalidLine
    /// A value that can't be read at all, such as a period with no end.
    case invalidValue
    case invalidRecurrence
    /// A property outside any component, or a component that is never closed.
    case unbalancedComponents
    /// Components nested deeper than any real document.
    case nestingTooDeep
}

/// Reads iCalendar and vCard text, accepting and refusing what ical.js does.
struct ICalParser {
    /// Bounds the recursion that writing and freeing a tree takes, so a hostile feed can't
    /// overflow the stack. ical.js has no limit; real files nest three deep.
    static let maximumDepth = 64

    /// Bounds the time one line can take, which grows with the square of its parameters.
    static let maximumParameters = 1_000

    private var roots: [ICalComponent] = []
    private var open: [ICalComponent] = []
    private var design: DesignSet?
    private var hasStrayEnd = false

    static func parse(_ text: String) throws(ICalParseError) -> [ICalComponent] {
        var parser = ICalParser()
        for line in lines(of: UTF16Text(text)) { try parser.handle(line) }
        guard parser.open.isEmpty else { throw .unbalancedComponents }
        return parser.roots
    }

    // MARK: Lines

    private static func lines(of text: UTF16Text) -> [UTF16Text] {
        let units = text.units
        guard var start = units.firstIndex(where: { !isBlank($0) }) else { return [] }
        var lines: [UTF16Text] = []
        var line: ArraySlice<UInt16> = []
        while start < units.endIndex {
            let feed = units[start...].firstIndex(of: 0x0A)
            var end = feed ?? units.endIndex
            if let feed, feed > start, units[feed - 1] == 0x0D { end = feed - 1 }
            if isBlank(units[start]) {
                line += units[(start + 1)..<max(end, start + 1)]
            } else {
                if !line.isEmpty { lines.append(UTF16Text(units: line)) }
                line = units[start..<end]
            }
            start = feed.map { $0 + 1 } ?? units.endIndex
        }
        let last = UTF16Text(units: line).trimmed
        if !last.isEmpty { lines.append(last) }
        return lines
    }

    private static func isBlank(_ unit: UInt16) -> Bool { unit == 0x20 || unit == 0x09 }

    // MARK: One line

    private mutating func handle(_ line: UTF16Text) throws(ICalParseError) {
        let colon = line.firstIndex(of: ":")
        let semicolon = line.firstIndex(of: ";")
        let name: String
        let value: UTF16Text
        var parameters: [ICalParameter] = []

        if let semicolon, colon.map({ semicolon < $0 }) ?? true {
            guard let design else { throw .unbalancedComponents }
            name = line.slice(0, semicolon).string.lowercased()
            let parsed = try Self.parameters(in: line.slice(semicolon), design: design)
            parameters = parsed.all
            guard let end = line.firstIndex(of: ":", from: semicolon + parsed.end) else {
                throw .invalidLine
            }
            value = line.slice(end + 1)
        } else if let colon {
            name = line.slice(0, colon).string.lowercased()
            value = line.slice(colon + 1)
            if name == "begin" { return try begin(value.string.lowercased()) }
            if name == "end" { return end() }
        } else {
            throw .invalidLine
        }
        try add(name: name, parameters: parameters, value: value)
    }

    private mutating func begin(_ name: String) throws(ICalParseError) {
        guard !hasStrayEnd else { throw .unbalancedComponents }
        guard open.count < Self.maximumDepth else { throw .nestingTooDeep }
        if design == nil { design = .forComponent(named: name) }
        open.append(ICalComponent(name: name))
    }

    /// Closes the innermost component, whatever name END gives, as ical.js does.
    private mutating func end() {
        guard let closed = open.popLast() else {
            hasStrayEnd = true
            return
        }
        if open.isEmpty {
            roots.append(closed)
        } else {
            open[open.count - 1].components.append(closed)
        }
    }

    private mutating func add(
        name: String, parameters: [ICalParameter], value: UTF16Text
    ) throws(ICalParseError) {
        guard let design else { throw .unbalancedComponents }
        var property = ICalProperty(name: name, type: "unknown", values: [])
        property.parameters = parameters
        if design.hasGroups, name.utf8.contains(UInt8(ascii: ".")) {
            // By scalar: as a `Character`, a dot can be joined to a combining mark after it.
            let parts = name.unicodeScalars.split(separator: ".", omittingEmptySubsequences: false)
            property.name = String(parts[1])
            property.setRawParameter("group", .single(String(parts[0])))
        }

        let details = design.properties[property.name]
        let declared = property.parameter("value")
        property.removeParameter("value")
        if !value.isEmpty, let detected = details?.detection.type(of: value) {
            property.type = detected
        } else {
            property.type = declared?.lowercased() ?? details?.defaultType ?? "unknown"
        }

        let isMultiValue = details?.isMultiValue ?? false
        if details?.isStructured ?? false {
            property.values = [
                try Self.value(
                    value, delimiter: ";", inner: isMultiValue ? "," : nil, type: property.type,
                    design: design, structured: true)
            ]
        } else if isMultiValue {
            property.values = try Self.values(
                value, delimiter: ",", inner: nil, type: property.type, design: design,
                structured: false)
        } else {
            property.values = [
                try ValueCodec.decode(
                    value, type: property.type, format: design.format, structured: false)
            ]
        }

        guard !open.isEmpty else {
            // ical.js fails here unless two components came before, when it drops the line.
            if roots.count < 2 { throw .unbalancedComponents }
            return
        }
        let current = open.count - 1
        // RFC 6350: a vCard 4.0 starts with its VERSION. Anything else is read as 3.0.
        if open[current].name == "vcard", open[current].properties.isEmpty,
            !(name == "version" && property.values == [.text("4.0")])
        {
            self.design = .vCard3
        }
        open[current].properties.append(property)
    }

    // MARK: Values

    private static func values(
        _ text: UTF16Text, delimiter: UTF16Text, inner: UTF16Text?, type: String,
        design: DesignSet, structured: Bool
    ) throws(ICalParseError) -> [ICalValue] {
        var values: [ICalValue] = []
        for piece in split(text, on: delimiter) {
            if let inner {
                values.append(
                    try value(
                        piece, delimiter: inner, inner: nil, type: type, design: design,
                        structured: structured))
            } else {
                values.append(
                    try ValueCodec.decode(
                        piece, type: type, format: design.format, structured: structured))
            }
        }
        return values
    }

    /// Several values as a list, or one on its own.
    private static func value(
        _ text: UTF16Text, delimiter: UTF16Text, inner: UTF16Text?, type: String,
        design: DesignSet, structured: Bool
    ) throws(ICalParseError) -> ICalValue {
        let all = try values(
            text, delimiter: delimiter, inner: inner, type: type, design: design,
            structured: structured)
        return all.count == 1 ? all[0] : .list(all)
    }

    private static func split(_ text: UTF16Text, on delimiter: UTF16Text) -> [UTF16Text] {
        var pieces: [UTF16Text] = []
        var start = 0
        while let end = text.firstUnescapedIndex(of: delimiter, from: start) {
            pieces.append(text.slice(start, end))
            start = end + delimiter.count
        }
        pieces.append(text.slice(start))
        return pieces
    }

    // MARK: Parameters

    /// Reads `;NAME=value;…` up to the colon. `end` is where to start looking for that colon.
    ///
    /// `end` is what ical.js works out from the last value's length after unescaping, so it falls
    /// short when the last parameter lists several quoted values. The property's value can then start
    /// at a colon inside the last of them. That is a bug, kept so both servers agree.
    private static func parameters(
        in line: UTF16Text, design: DesignSet
    ) throws(ICalParseError) -> (all: [ICalParameter], end: Int) {
        var result = ICalProperty(name: "", type: "", values: [])
        var end: Int?
        var nameStart = 1
        var position = 0
        var isLast = false
        var count = 0

        // The first colon at or after a position. Positions only grow, so one found earlier is
        // still the answer until it is passed; searching the rest of the line again for every
        // parameter took time that grew with the square of a long line.
        var lastSearch: (from: Int, found: Int?)?
        func firstColon(from start: Int) -> Int? {
            if let lastSearch, start >= lastSearch.from {
                guard let found = lastSearch.found else { return nil }
                if found >= start { return found }
            }
            let found = line.firstIndex(of: ":", from: start)
            lastSearch = (start, found)
            return found
        }

        while !isLast, let equals = line.firstIndex(of: "=", from: position + 1) {
            let name = line.slice(nameStart, equals).string.lowercased()
            count += 1
            if name.isEmpty || count > maximumParameters { throw .invalidLine }
            let details = design.parameters[name]
            let isMultiValue = details?.isMultiValue ?? false

            var valueStart = equals + 1
            let valueEnd: Int
            if line[valueStart] == "\"" {
                valueStart += 1
                var quote = line.firstIndex(of: "\"", from: valueStart)
                while isMultiValue, let closing = quote, line[closing + 1] == ",",
                    line[closing + 2] == "\""
                {
                    quote = line.firstIndex(of: "\"", from: closing + 3)
                }
                guard let quote else { throw .invalidLine }
                valueEnd = quote
                position = quote
                let next = line.firstIndex(of: ";", from: quote)
                let colon = firstColon(from: quote)
                if let next, colon.map({ next <= $0 }) ?? true {
                    nameStart = next + 1
                } else {
                    isLast = true
                }
            } else {
                let next = line.firstIndex(of: ";", from: valueStart)
                let colon = firstColon(from: valueStart)
                if let next, colon.map({ next <= $0 }) ?? true {
                    valueEnd = next
                    nameStart = next + 1
                    position = next
                } else {
                    valueEnd = colon ?? line.count
                    isLast = true
                }
            }

            let written = line.slice(valueStart, valueEnd)
            let text = unescapeParameter(written)
            let start = valueStart + (written.count - text.count)
            let type = details?.type ?? "text"
            var pieces = [text]
            if isMultiValue {
                pieces = split(text, on: details?.quotesEachValue == true ? "\",\"" : ",")
            }
            var values: [ICalParameterValue] = []
            for piece in pieces {
                let value = try ValueCodec.decode(
                    piece, type: type, format: design.format, structured: false)
                values.append(.single(value.text ?? ""))
            }
            end = start + values.reduce(0) { $0 + ($1.first?.utf16.count ?? 0) }

            let value = values.count == 1 ? values[0] : .list(values)
            if isMultiValue, let existing = result.rawParameter(name) {
                if case .list(let earlier) = existing {
                    result.setRawParameter(name, .list(earlier + [value]))
                } else {
                    result.setRawParameter(name, .list([existing, value]))
                }
            } else {
                result.setRawParameter(name, value)
            }
        }
        guard let end else { throw .invalidLine }
        return (result.parameters, end)
    }

    /// RFC 6868: `^'`, `^n` and `^^`.
    private static func unescapeParameter(_ text: UTF16Text) -> UTF16Text {
        guard text.contains("^") else { return text }
        var out: ArraySlice<UInt16> = []
        var index = 0
        while let unit = text[index] {
            index += 1
            let replacement: UInt16
            switch unit == 0x5E ? text[index].flatMap(Unicode.Scalar.init) : nil {
            case "'": replacement = 0x22
            case "n": replacement = 0x0A
            case "^": replacement = 0x5E
            default:
                out.append(unit)
                continue
            }
            out.append(replacement)
            index += 1
        }
        return UTF16Text(units: out)
    }
}

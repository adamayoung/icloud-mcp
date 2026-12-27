// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at http://mozilla.org/MPL/2.0/.
//
// Ported from ical.js 2.2.1 (https://github.com/kewisch/ical.js).
// Portions Copyright (C) Philipp Kewisch

/// Writes components as ical.js does: upper-case names, properties before nested components, VALUE=
/// only when the type isn't the property's default, and lines folded at 75 bytes.
enum ICalSerializer {
    static func serialize(_ component: ICalComponent) -> String {
        var name = component.name
        if name == "vcard", let first = component.properties.first,
            !(first.name == "version" && first.values.first == .text("4.0"))
        {
            name = "vcard3"
        }
        var out = ""
        write(component, design: .forComponent(named: name), to: &out)
        return out
    }

    private static func write(
        _ component: ICalComponent, design: DesignSet, to out: inout String
    ) {
        let name = component.name.uppercased()
        out += "BEGIN:\(name)\r\n"
        for property in component.properties {
            fold(line(for: property, design: design), to: &out)
            out += "\r\n"
        }
        for child in component.components {
            write(child, design: design, to: &out)
            out += "\r\n"
        }
        out += "END:\(name)"
    }

    /// One property as an unfolded line.
    static func line(for property: ICalProperty, design: DesignSet) -> String {
        var line = property.name.uppercased()
        if design.hasGroups, let group = property.parameter("group"), !group.isEmpty {
            line = "\(group.uppercased()).\(line)"
        }
        for parameter in property.parameters
        where !(design.hasGroups && parameter.name == "group") {
            let details = design.parameters[parameter.name]
            let value: String
            if case .list(let values) = parameter.value {
                value = values.flatMap(\.all)
                    .map { quote($0, always: details?.quotesEachValue ?? false) }
                    .joined(separator: ",")
            } else {
                value = quote(parameter.value.first ?? "", always: false)
            }
            line += ";\(parameter.name.uppercased())=\(value)"
        }
        guard !property.values.isEmpty else { return line + ":" }

        let details = design.properties[property.name]
        if property.type != details?.defaultType ?? "unknown" {
            line += ";VALUE=\(property.type.uppercased())"
        }
        line += ":"
        if details?.isStructured ?? false, case .list(let parts) = property.values[0] {
            return line
                + parts.map {
                    ValueCodec.encode(
                        $0, type: property.type, format: design.format, structured: true)
                }.joined(separator: ";")
        }
        let written = details?.isMultiValue ?? false ? property.values : [property.values[0]]
        return line
            + written.map {
                ValueCodec.encode($0, type: property.type, format: design.format, structured: false)
            }.joined(separator: ",")
    }

    private static func quote(_ value: String, always: Bool) -> String {
        var escaped = ""
        var needsQuotes = always
        for scalar in value.unicodeScalars {
            switch scalar {
            case "\"": escaped += "^'"
            case "\n": escaped += "^n"
            case "^": escaped += "^^"
            default:
                if scalar == "," || scalar == ":" || scalar == ";" { needsQuotes = true }
                escaped.unicodeScalars.append(scalar)
            }
        }
        return needsQuotes ? "\"\(escaped)\"" : escaped
    }

    /// Folds after 75 bytes, between characters. The leading space of a continuation isn't counted,
    /// so those lines reach 76 bytes, as ical.js writes them.
    private static func fold(_ line: String, to out: inout String) {
        var length = 0
        for scalar in line.unicodeScalars {
            let bytes = UTF8.width(scalar)
            if length + bytes > 75 {
                out += "\r\n "
                length = 0
            }
            length += bytes
            out.unicodeScalars.append(scalar)
        }
    }
}

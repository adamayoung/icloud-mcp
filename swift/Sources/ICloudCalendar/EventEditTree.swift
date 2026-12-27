import ContentLineKit
import ICalRecurrence

/// A calendar being edited, as ical.js holds one: components and properties that are changed in
/// place, with dates read when they are asked for.
///
/// The editing code is a port of `edit.ts`, which leans on that behaviour. A date that the edit set
/// keeps the zone it was given, and a date read from the file gets the zone the calendar has for its
/// TZID at that moment, so a VTIMEZONE added by the edit counts from then on.
final class EditComponent {
    let name: String
    var properties: [EditProperty]
    var components: [EditComponent]
    private(set) weak var parent: EditComponent?
    /// Zones read from this calendar's VTIMEZONEs so far, and whether each has rules.
    private var zones: [String: (zone: ICalTimeZone, hasRules: Bool)] = [:]

    init(_ component: ICalComponent) {
        name = component.name
        properties = component.properties.map(EditProperty.init)
        components = component.components.map(EditComponent.init)
        for property in properties { property.parent = self }
        for child in components { child.parent = self }
    }

    init(name: String) {
        self.name = name
        properties = []
        components = []
    }

    /// The component as it stands, for writing.
    var snapshot: ICalComponent {
        ICalComponent(name: name, properties: properties.map(\.raw), components: components.map(\.snapshot))
    }

    private var root: EditComponent {
        var top = self
        while let next = top.parent { top = next }
        return top
    }

    /// The zone ical.js gives a time with this TZID: the calendar's VTIMEZONE when it has one.
    func zone(tzid: String?) -> ICalZone {
        let top = root
        if let tzid, !tzid.isEmpty, top.name == "vcalendar" {
            if let known = top.zones[tzid] { return .defined(known.zone) }
            for candidate in top.components where candidate.name == "vtimezone" {
                guard candidate.property("tzid")?.raw.values.first?.text == tzid else { continue }
                let raw = candidate.snapshot
                let zone = CalendarDocument.zone(tzid, raw)
                let hasRules =
                    !raw.components(named: "standard").isEmpty || !raw.components(named: "daylight").isEmpty
                top.zones[tzid] = (zone, hasRules)
                return .defined(zone)
            }
        }
        return ICalZone.resolve(tzid: tzid, definitions: [])
    }

    /// Whether the time's zone is defined by a VTIMEZONE with rules in this calendar.
    func hasZoneRules(_ time: ICalTime) -> Bool {
        guard case .defined(let zone) = time.zone else { return false }
        return root.zones.values.contains { $0.zone == zone && $0.hasRules }
    }

    // MARK: Properties

    func property(_ name: String) -> EditProperty? { properties.first { $0.raw.name == name } }

    func properties(named name: String) -> [EditProperty] { properties.filter { $0.raw.name == name } }

    func hasProperty(_ name: String) -> Bool { properties.contains { $0.raw.name == name } }

    func removeProperties(named name: String) { properties.removeAll { $0.raw.name == name } }

    func remove(_ property: EditProperty) { properties.removeAll { $0 === property } }

    @discardableResult
    func add(_ raw: ICalProperty) -> EditProperty {
        let property = EditProperty(raw)
        property.parent = self
        properties.append(property)
        return property
    }

    func addText(_ name: String, _ text: String) { add(ICalProperty(name: name, text: text)) }

    /// `updatePropertyWithValue`: new values for the first property of this name, or a new property.
    func update(_ name: String, type: String, value: ICalValue) {
        if let existing = property(name) {
            existing.raw.type = type
            existing.raw.values = [value]
            existing.clearLive()
        } else {
            add(ICalProperty(name: name, type: type, values: [value]))
        }
    }

    /// The first value of the first property of this name, when it is a date or a date-time.
    func time(_ name: String) throws -> ICalTime? {
        try property(name)?.times().first
    }

    // MARK: Components

    func components(named name: String) -> [EditComponent] { components.filter { $0.name == name } }

    @discardableResult
    func add(_ child: EditComponent) -> EditComponent {
        child.parent = self
        components.append(child)
        return child
    }

    func remove(_ child: EditComponent) { components.removeAll { $0 === child } }

    func removeComponents(named name: String) { components.removeAll { $0.name == name } }
}

final class EditProperty {
    var raw: ICalProperty
    weak var parent: EditComponent?
    /// The times an edit gave this property, which keep the zone they were given.
    private var liveTimes: [ICalTime]?

    init(_ raw: ICalProperty) {
        self.raw = raw
    }

    var isTime: Bool { raw.type == "date" || raw.type == "date-time" }

    func clearLive() { liveTimes = nil }

    /// The property's times. Empty when it holds something else, such as a period.
    func times() throws -> [ICalTime] {
        if let liveTimes { return liveTimes }
        guard isTime else { return [] }
        let zone = parent?.zone(tzid: Values.parameter(raw, "tzid")) ?? .floating
        return try raw.values.indices.map { try CalendarDocument.time(raw, $0, zone: zone) }
    }

    func set(_ time: ICalTime) {
        raw.type = time.isDate ? "date" : "date-time"
        raw.values = [.text(time.description)]
        liveTimes = [time]
    }

    /// The rule of an RRULE, nil when the property holds something else.
    func rule() throws -> ICalRecurrenceRule? {
        guard raw.type == "recur", let text = raw.values.first?.text else { return nil }
        return try ICalRecurrenceRule(icalendar: text)
    }

    func set(_ rule: ICalRecurrenceRule) {
        raw.type = "recur"
        raw.values = [.text(rule.description)]
    }
}

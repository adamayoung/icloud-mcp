import DAVKit
import Foundation

/// Reads a calendar collection out of the properties iCloud lists for it.
enum CalendarProperties {
    static let request = """
        <d:propfind \(DAVService.calendar.namespaces) xmlns:a="http://apple.com/ns/ical/" \
        xmlns:cs="http://calendarserver.org/ns/">
          <d:prop>
            <d:resourcetype/>
            <d:displayname/>
            <d:current-user-privilege-set/>
            <s:calendar-description/>
            <s:calendar-timezone/>
            <s:supported-calendar-component-set/>
            <a:calendar-color/>
            <d:sync-token/>
            <cs:source/>
          </d:prop>
        </d:propfind>
        """

    /// Nil for anything that is not a calendar: the inbox, outbox and notification collections.
    static func collection(id: String, _ response: DAVResponseItem) -> CalendarCollection? {
        guard let type = response.property("resourcetype") else { return nil }
        // CalendarServer marks a subscription as `subscribed`, with the feed's address in `source`.
        let subscribed = type.has("subscribed")
        guard subscribed || type.has("calendar") else { return nil }

        let components = (response.property("supported-calendar-component-set")?.all("comp") ?? [])
            .compactMap { $0.attributes["name"]?.uppercased() }
        let privileges = (response.property("current-user-privilege-set")?.all("privilege") ?? [])
            .flatMap { $0.children.map(\.name) }
        let canWrite = privileges.contains { ["write", "write-content", "all"].contains($0) }

        var subscription: CalendarCollection.Subscription?
        if subscribed {
            let source = response.property("source")
            let href = Values.trim(source?.firstHref ?? source?.text ?? "")
            subscription = .init(feed: href.isEmpty ? nil : FeedURL(href: href))
        }
        return CalendarCollection(
            id: id,
            displayName: response.text("displayname"),
            description: response.text("calendar-description"),
            color: color(response.text("calendar-color")),
            timeZone: timeZone(response.text("calendar-timezone")),
            components: components,
            readOnly: subscribed || (!privileges.isEmpty && !canWrite),
            subscription: subscription,
            syncToken: subscribed ? nil : response.text("sync-token")
        )
    }

    /// `#RRGGBB`. iCloud sends `#RRGGBBAA`; the alpha is dropped.
    static func color(_ value: String?) -> String? {
        guard let value, !value.isEmpty else { return nil }
        var hex = Array(Values.trim(value).utf8)
        if hex.first == UInt8(ascii: "#") { hex.removeFirst() }
        guard hex.count == 6 || hex.count == 8, hex.allSatisfy(\.isHexDigit) else { return nil }
        return "#" + String(decoding: hex.prefix(6), as: UTF8.self).uppercased()
    }

    private static func isLineEnd(_ scalar: Unicode.Scalar) -> Bool {
        scalar == "\n" || scalar == "\r" || scalar == "\u{2028}" || scalar == "\u{2029}"
    }

    /// `X-WR-TIMEZONE`, or the first `TZID`, of a `calendar-timezone` VCALENDAR.
    static func timeZone(_ ics: String?) -> String? {
        guard let ics, !ics.isEmpty else { return nil }
        let text = Array(ics.unicodeScalars)

        /// The rest of the line after `marker` at the start of a line then `:`, as the TypeScript
        /// patterns `^X-WR-TIMEZONE:(.+)$` and `^TZID[^:]*:(.+)$` capture it.
        func capture(after marker: String, skippingToColon: Bool) -> String? {
            let wanted = Array(marker.unicodeScalars)
            var start = 0
            while start + wanted.count <= text.count {
                let atLineStart = start == 0 || isLineEnd(text[start - 1])
                if atLineStart && Array(text[start..<start + wanted.count]) == wanted {
                    var index = start + wanted.count
                    if skippingToColon {
                        while index < text.count && text[index] != ":" { index += 1 }
                        index += 1
                    }
                    if index <= text.count {
                        var end = index
                        while end < text.count && !isLineEnd(text[end]) { end += 1 }
                        if end > index {
                            var value = String.UnicodeScalarView()
                            value.append(contentsOf: text[index..<end])
                            return Values.trim(String(value))
                        }
                    }
                }
                start += 1
            }
            return nil
        }
        return capture(after: "X-WR-TIMEZONE:", skippingToColon: false)
            ?? capture(after: "TZID", skippingToColon: true)
    }
}

extension UInt8 {
    fileprivate var isHexDigit: Bool {
        (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(self)
            || (UInt8(ascii: "a")...UInt8(ascii: "f")).contains(self)
            || (UInt8(ascii: "A")...UInt8(ascii: "F")).contains(self)
    }
}

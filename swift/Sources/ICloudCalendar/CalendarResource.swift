import DAVKit
import Foundation
import ICloudCore

/// The ids callers pass, and the URLs they stand for inside the caller's own calendar home.
enum CalendarResource {
    /// The last segment of a URL, decoded: a calendar's id, or a resource name such as `event.ics`.
    static func name(of url: URL) -> String {
        let segment = DAVURL.path(of: url).split(separator: "/").last.map(String.init) ?? ""
        return segment.removingPercentEncoding ?? segment
    }

    /// Whether a name from the caller stays one segment, so an id can't leave the home.
    static func isSafe(_ name: String) -> Bool {
        (1...255).contains(name.utf16.count) && name != "." && name != ".."
            && !name.utf8.contains(UInt8(ascii: "/")) && !name.utf8.contains(UInt8(ascii: "\\"))
    }

    static func encode(_ name: String) -> String {
        name.addingPercentEncoding(withAllowedCharacters: unreserved) ?? ""
    }

    private static let unreserved = CharacterSet(
        charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_.!~*'()")

    /// `<calendar id>/<resource>` as its calendar and its URL under `home`.
    static func event(_ id: EventID, in home: URL) throws(ICloudError) -> (calendarID: String, url: URL) {
        let text = id.rawValue
        guard let slash = text.utf8.firstIndex(of: UInt8(ascii: "/")) else {
            throw .refused("Invalid event id: \(text)")
        }
        let calendarID = String(text[..<slash])
        let resource = String(text[text.index(after: slash)...])
        guard isSafe(calendarID), isSafe(resource),
            let url = URL(string: home.absoluteString + encode(calendarID) + "/" + encode(resource))
        else { throw .refused("Invalid event id: \(text)") }
        return (calendarID, url)
    }

    /// The collection of the calendar with this id under `home`.
    static func calendar(_ id: String, in home: URL, advice: CalendarAdvice) throws(ICloudError) -> URL {
        guard isSafe(id), let url = URL(string: home.absoluteString + encode(id) + "/") else {
            throw .notFound("Unknown calendar id(s): \(id). \(advice.listCalendars)")
        }
        return url
    }
}

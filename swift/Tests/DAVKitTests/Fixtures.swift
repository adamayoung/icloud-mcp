import DAVKit
import DAVTestSupport
import Foundation
import ICloudCore
import Testing

/// The addresses and answers of the fake calendar account, the same as the TypeScript tests use.
enum Fake {
    static let root = "https://caldav.icloud.com/"
    static let principal = "https://caldav.icloud.com/123456/principal/"
    static let home = "https://p42-caldav.icloud.com/123456/calendars/"
    static let calendar = "https://p42-caldav.icloud.com/123456/calendars/home/"
    static let event = "https://p42-caldav.icloud.com/123456/calendars/home/event-1.ics"

    static let principalAnswer = FakeICloud.multistatus(
        "<response><href>/</href>"
            + FakeICloud.ok(
                "<current-user-principal><href>/123456/principal/</href></current-user-principal>")
            + "</response>")

    /// iCloud writes the home with an explicit port.
    static let homeAnswer = FakeICloud.multistatus(
        "<response><href>/123456/principal/</href>"
            + FakeICloud.ok(
                "<cal:calendar-home-set><href xmlns=\"DAV:\">https://p42-caldav.icloud.com:443/123456/calendars</href>"
                    + "</cal:calendar-home-set>")
            + "</response>")

    static let discovery: [FakeICloud.Route] = [
        FakeICloud.route("PROPFIND", root, FakeICloud.xml(principalAnswer)),
        FakeICloud.route("PROPFIND", principal, FakeICloud.xml(homeAnswer)),
    ]

    static func iCloud(_ routes: [FakeICloud.Route] = []) -> FakeICloud {
        FakeICloud(routes: routes + discovery)
    }

    static func client(_ transport: any DAVTransport, service: DAVService = .calendar) throws -> DAVClient {
        DAVClient(service: service, credentials: try FakeICloud.credentials(), transport: transport)
    }

    static func url(_ text: String) throws -> URL {
        try #require(URL(string: text))
    }

    static let messages = DAVWriteMessages(
        changed: "CHANGED",
        exists: "EXISTS",
        checkHint: "Check it.",
        outsideHome: "OUTSIDE"
    )

    static func events(_ objects: [(href: String, ics: String)]) -> String {
        FakeICloud.multistatus(
            objects.map { object in
                "<response><href>\(object.href)</href>"
                    + FakeICloud.ok(
                        "<getetag>\"etag-1\"</getetag><cal:calendar-data>\(object.ics)</cal:calendar-data>")
                    + "</response>"
            }.joined())
    }
}

/// Runs `body` and returns the ``ICloudError`` it throws.
func iCloudError(_ body: () async throws -> Void) async -> ICloudError? {
    do {
        try await body()
        return nil
    } catch let error as ICloudError {
        return error
    } catch {
        Issue.record("Not an ICloudError: \(error)")
        return nil
    }
}

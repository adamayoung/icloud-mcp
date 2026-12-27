import DAVKit
import DAVTestSupport
import Foundation
import ICloudCore
import Testing

@Suite struct DAVClientReadTests {
    @Test func discoversTheHomeThroughThePrincipalOnce() async throws {
        let iCloud = Fake.iCloud()
        let client = try Fake.client(iCloud)
        #expect(try await client.home().absoluteString == Fake.home)
        #expect(
            iCloud.requests.map { [$0.method, $0.url.absoluteString, $0.headers["Depth"] ?? ""] } == [
                ["PROPFIND", Fake.root, "0"],
                ["PROPFIND", Fake.principal, "0"],
            ])
        #expect(iCloud.requests.allSatisfy { $0.headers["Authorization"] == FakeICloud.authorization })
        #expect(FakeICloud.body(iCloud.requests[1]).contains("calendar-home-set"))

        _ = try await client.home()
        _ = try await client.principalURL()
        #expect(iCloud.requests.count == 2)
    }

    @Test func contactsAskForTheAddressBookHomeAtTheirOwnStart() async throws {
        let home = FakeICloud.multistatus(
            "<response><href>/9/principal/</href>"
                + FakeICloud.ok(
                    "<card:addressbook-home-set><href>https://p42-contacts.icloud.com:443/9/carddavhome/</href>"
                        + "</card:addressbook-home-set>")
                + "</response>")
        let iCloud = FakeICloud(routes: [
            FakeICloud.route(
                "PROPFIND", "https://contacts.icloud.com/",
                FakeICloud.xml(
                    FakeICloud.multistatus(
                        "<response><href>/</href>"
                            + FakeICloud.ok(
                                "<current-user-principal><href>/9/principal/</href></current-user-principal>")
                            + "</response>"))),
            FakeICloud.route("PROPFIND", "https://contacts.icloud.com/9/principal/", FakeICloud.xml(home)),
        ])
        let client = try Fake.client(iCloud, service: .contacts)
        #expect(try await client.home().absoluteString == "https://p42-contacts.icloud.com/9/carddavhome/")
        #expect(FakeICloud.body(iCloud.requests[1]).contains("addressbook-home-set"))
    }

    @Test func aMissingPrincipalOrHomeIsUnavailable() async throws {
        let empty = FakeICloud.xml(FakeICloud.multistatus(""))
        let noPrincipal = FakeICloud(routes: [FakeICloud.route("PROPFIND", Fake.root, empty)])
        let first = await iCloudError { _ = try await Fake.client(noPrincipal).home() }
        #expect(first == .unavailable(.init(code: "NO_PRINCIPAL")))

        let noHome = FakeICloud(routes: [
            FakeICloud.route("PROPFIND", Fake.principal, empty), Fake.discovery[0],
        ])
        let second = await iCloudError { _ = try await Fake.client(noHome).home() }
        #expect(second == .unavailable(.init(code: "NO_HOME")))
    }

    @Test func multigetAsksForPathsAndReturnsResources() async throws {
        let answer = Fake.events([
            ("/123456/calendars/home/event-1.ics", "BEGIN:VCALENDAR&#13;\nEND:VCALENDAR&#13;\n"),
            ("/123456/calendars/home/gone.ics", ""),
        ])
        let iCloud = Fake.iCloud([FakeICloud.route("REPORT", Fake.calendar, FakeICloud.xml(answer))])
        let client = try Fake.client(iCloud)
        let weird = try Fake.url("https://p42-caldav.icloud.com/123456/calendars/home/a%20%3Cb%3E&'.ics")
        let resources = try await client.multiget(
            in: try Fake.url(Fake.calendar), urls: [try Fake.url(Fake.event), weird])

        #expect(
            resources == [
                DAVResource(
                    url: try Fake.url(Fake.event), etag: "\"etag-1\"",
                    data: "BEGIN:VCALENDAR\r\nEND:VCALENDAR")
            ])
        let request = try #require(iCloud.requests.last)
        #expect(request.headers["Depth"] == "1")
        let body = FakeICloud.body(request)
        #expect(
            body.contains("<s:calendar-multiget xmlns:d=\"DAV:\" xmlns:s=\"urn:ietf:params:xml:ns:caldav\">"))
        #expect(body.contains("<d:prop><d:getetag/><s:calendar-data/></d:prop>"))
        #expect(body.contains("<d:href>/123456/calendars/home/event-1.ics</d:href>"))
        #expect(body.contains("<d:href>/123456/calendars/home/a%20%3Cb%3E&#38;&#39;.ics</d:href>"))

        #expect(try await client.multiget(in: try Fake.url(Fake.calendar), urls: []).isEmpty)
    }

    @Test func oneResourceComesFromItsCollectionOrIsNil() async throws {
        let iCloud = Fake.iCloud([
            { request in
                guard request.method == "REPORT", request.url.absoluteString == Fake.calendar else {
                    return nil
                }
                let found = FakeICloud.body(request).contains("event-1.ics")
                return FakeICloud.xml(
                    found
                        ? Fake.events([("/123456/calendars/home/event-1.ics", "BEGIN:VCALENDAR")])
                        : FakeICloud.multistatus(
                            "<response><href>/123456/calendars/home/none.ics</href>"
                                + "<status>HTTP/1.1 404 Not Found</status></response>"))
            }
        ])
        let client = try Fake.client(iCloud)
        #expect(try await client.resource(at: try Fake.url(Fake.event))?.data == "BEGIN:VCALENDAR")
        let missing = try Fake.url("https://p42-caldav.icloud.com/123456/calendars/home/none.ics")
        #expect(try await client.resource(at: missing) == nil)
    }

    @Test func syncCollectionSplitsChangedFromRemovedAndSpotsAnExpiredToken() async throws {
        let answer = FakeICloud.multistatus(
            """
            <response><href>/123456/calendars/home/</href>\(FakeICloud.ok("<getetag>\"c\"</getetag>"))</response>
            <response><href>/123456/calendars/home/new.ics</href>\(FakeICloud.ok("<getetag>\"n\"</getetag>"))</response>
            <response><href>/123456/calendars/home/old.ics</href><status>HTTP/1.1 404 Not Found</status></response>
            <sync-token>token-2</sync-token>
            """)
        let iCloud = Fake.iCloud([
            { request in
                guard request.method == "REPORT" else { return nil }
                let body = FakeICloud.body(request)
                if body.contains("<d:sync-token>stale&#60;</d:sync-token>") {
                    return DAVResponse(status: 403)
                }
                if body.contains("conflict") { return DAVResponse(status: 409) }
                if body.contains("broken") { return FakeICloud.xml(FakeICloud.multistatus("")) }
                return FakeICloud.xml(answer)
            }
        ])
        let client = try Fake.client(iCloud)
        let calendar = try Fake.url(Fake.calendar)
        #expect(
            try await client.syncCollection(calendar, token: "token-1")
                == .changes(
                    token: "token-2",
                    changed: [try Fake.url(Fake.calendar + "new.ics")],
                    removed: [try Fake.url(Fake.calendar + "old.ics")]
                ))
        #expect(try await client.syncCollection(calendar, token: "stale<") == .expired)
        #expect(try await client.syncCollection(calendar, token: "conflict") == .expired)
        let error = await iCloudError { _ = try await client.syncCollection(calendar, token: "broken") }
        #expect(error == .unavailable(.init(code: "NO_SYNC_TOKEN")))
    }

    @Test func statusesBecomeOurOwnErrors() async throws {
        func error(_ response: DAVResponse) async throws -> ICloudError? {
            let iCloud = FakeICloud(routes: [{ _ in response }])
            return await iCloudError { _ = try await Fake.client(iCloud).principalURL() }
        }
        #expect(try await error(DAVResponse(status: 401)) == .authenticationRejected)
        #expect(try await error(DAVResponse(status: 404)) == .notFound("Not found in iCloud Calendar"))
        #expect(try await error(DAVResponse(status: 503)) == .unavailable(.init(status: 503)))
        #expect(
            try await error(FakeICloud.xml("<html>Sign in, me@icloud.com</html>", status: 200))
                == .unavailable(.init(status: 200, code: "BAD_RESPONSE")))
        #expect(
            try await error(FakeICloud.xml("not xml"))
                == .unavailable(.init(status: 207, code: "BAD_RESPONSE")))
    }

    @Test func aTransportFailureNeverQuotesTheTransport() async throws {
        struct Failing: DAVTransport {
            let error: any Error
            func send(_ request: DAVRequest, timeout: Duration) async throws -> DAVResponse { throw error }
        }
        struct Leaky: Error { let text = "me@icloud.com abcd-efgh-ijkl-mnop" }

        let timedOut = await iCloudError {
            _ = try await Fake.client(Failing(error: DAVTransportError.timedOut)).home()
        }
        #expect(timedOut == .unavailable(.init(code: "ETIMEDOUT")))
        let failed = await iCloudError { _ = try await Fake.client(Failing(error: Leaky())).home() }
        #expect(failed == .unavailable(.init(code: "REQUEST_FAILED")))
        #expect(!"\(String(describing: failed))".contains("icloud.com"))
    }
}

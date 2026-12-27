import DAVKit
import DAVTestSupport
import Foundation
import ICloudCore
import Testing

/// Where credentials go, and what a write may touch.
@Suite struct DAVClientSafetyTests {
    private func redirect(_ location: String?, status: Int = 302) -> DAVResponse {
        DAVResponse(status: status, headers: location.map { ["location": $0] } ?? [:])
    }

    @Test func aRedirectInsideICloudIsFollowedWithCredentials() async throws {
        let iCloud = FakeICloud(
            routes: [
                FakeICloud.route("PROPFIND", Fake.root, redirect("https://p42-caldav.icloud.com:443/start/")),
                FakeICloud.route(
                    "PROPFIND", "https://p42-caldav.icloud.com/start/", FakeICloud.xml(Fake.principalAnswer)),
            ])
        let principal = try await Fake.client(iCloud).principalURL()
        #expect(principal.absoluteString == "https://p42-caldav.icloud.com/123456/principal/")
        #expect(iCloud.requests.count == 2)
        #expect(iCloud.requests.allSatisfy { $0.headers["Authorization"] == FakeICloud.authorization })
    }

    @Test(arguments: [
        "https://evil.example.com/", "http://caldav.icloud.com/", "https://icloud.com.evil.example/",
        "https://user:pw@caldav.icloud.com/", "https://p1.icloud-content.com/x", "//evil.example.com/",
    ])
    func aRedirectAnywhereElseIsRefusedBeforeAnythingIsSent(location: String) async throws {
        let iCloud = FakeICloud(routes: [FakeICloud.route("PROPFIND", Fake.root, redirect(location))])
        let error = await iCloudError { _ = try await Fake.client(iCloud).principalURL() }
        guard case .refused = error else {
            Issue.record("Expected a refusal, got \(String(describing: error))")
            return
        }
        #expect(iCloud.requests.count == 1)
    }

    @Test func redirectsWithoutALocationOrWithoutEndAreErrors() async throws {
        let none = FakeICloud(routes: [{ _ in DAVResponse(status: 302) }])
        let first = await iCloudError { _ = try await Fake.client(none).principalURL() }
        #expect(first == .unavailable(.init(status: 302, code: "BAD_REDIRECT")))

        let loop = FakeICloud(routes: [{ _ in DAVResponse(status: 301, headers: ["location": "/again"]) }])
        let second = await iCloudError { _ = try await Fake.client(loop).principalURL() }
        #expect(second == .unavailable(.init(code: "TOO_MANY_REDIRECTS")))
        #expect(loop.requests.count == 6)
    }

    @Test func aStartOutsideICloudNeverSeesARequest() async throws {
        let iCloud = FakeICloud()
        let client = try Fake.client(iCloud)
        for address in ["https://example.com/a.ics", "http://caldav.icloud.com/a.ics", "file:///etc/passwd"] {
            let url = try Fake.url(address)
            let error = await iCloudError { _ = try await client.multiget(in: url, urls: [url]) }
            #expect(error == .refused("Refusing to send credentials to a host that is not iCloud"))
            let download = await iCloudError { _ = try await client.download(url, maxBytes: 10) }
            #expect(download == .refused("Refusing to send credentials to a host that is not iCloud"))
        }
        #expect(iCloud.requests.isEmpty)
    }

    // MARK: Writes

    @Test func putCreatesOrReplacesWithACondition() async throws {
        let iCloud = Fake.iCloud([
            FakeICloud.route("PUT", Fake.event, DAVResponse(status: 201, headers: ["etag": "\"new\""]))
        ])
        let client = try Fake.client(iCloud)
        let url = try Fake.url(Fake.event)
        let created = try await client.put(
            url, body: "BEGIN:VCALENDAR", precondition: .create, depth: 2, messages: Fake.messages)
        #expect(created == "\"new\"")
        var request = try #require(iCloud.requests.last)
        #expect(request.headers["If-None-Match"] == "*")
        #expect(request.headers["If-Match"] == nil)
        #expect(request.headers["Content-Type"] == "text/calendar; charset=utf-8")
        #expect(request.headers["Authorization"] == FakeICloud.authorization)
        #expect(FakeICloud.body(request) == "BEGIN:VCALENDAR")
        #expect(!request.readsBody)

        try await client.put(url, body: "X", precondition: .etag("\"old\""), messages: Fake.messages)
        request = try #require(iCloud.requests.last)
        #expect(request.headers["If-Match"] == "\"old\"")
        #expect(request.headers["If-None-Match"] == nil)
    }

    @Test func deleteIsConditionalOnTheVersionRead() async throws {
        let iCloud = Fake.iCloud([FakeICloud.route("DELETE", Fake.event, DAVResponse(status: 204))])
        try await Fake.client(iCloud).delete(
            try Fake.url(Fake.event), etag: "\"old\"", depth: 2, messages: Fake.messages)
        let request = try #require(iCloud.requests.last)
        #expect(request.method == "DELETE")
        #expect(request.headers["If-Match"] == "\"old\"")
        #expect(request.body == nil)
    }

    @Test func aFailedConditionSaysWhichAndWritesNothing() async throws {
        let iCloud = Fake.iCloud([
            { $0.method == "PUT" || $0.method == "DELETE" ? DAVResponse(status: 412) : nil }
        ])
        let client = try Fake.client(iCloud)
        let url = try Fake.url(Fake.event)
        let create = await iCloudError {
            try await client.put(url, body: "X", precondition: .create, messages: Fake.messages)
        }
        #expect(create == .changedSincePreview("EXISTS"))
        let replace = await iCloudError {
            try await client.put(url, body: "X", precondition: .etag("e"), messages: Fake.messages)
        }
        #expect(replace == .changedSincePreview("CHANGED"))
        let delete = await iCloudError { try await client.delete(url, etag: "e", messages: Fake.messages) }
        #expect(delete == .changedSincePreview("CHANGED"))
    }

    @Test func aWriteThatMayHaveHappenedIsNeverAPlainFailure() async throws {
        let url = try Fake.url(Fake.event)
        let down = Fake.iCloud([{ $0.method == "PUT" ? DAVResponse(status: 503) : nil }])
        let fromStatus = await iCloudError {
            try await Fake.client(down).put(url, body: "X", precondition: .create, messages: Fake.messages)
        }
        #expect(
            fromStatus
                == .unconfirmedWrite(
                    "iCloud Calendar returned HTTP 503; the change may or may not have been saved. Check it.")
        )

        struct Dropping: DAVTransport {
            let inner = Fake.iCloud()
            func send(_ request: DAVRequest, timeout: Duration) async throws -> DAVResponse {
                if request.method == "DELETE" { throw DAVTransportError.timedOut }
                return try await inner.send(request, timeout: timeout)
            }
        }
        let fromTimeout = await iCloudError {
            try await Fake.client(Dropping()).delete(url, etag: "e", messages: Fake.messages)
        }
        #expect(
            fromTimeout
                == .unconfirmedWrite(
                    "Request to iCloud Calendar timed out; the change may or may not have been saved. Check it."
                ))

        // A 4xx is a definite no.
        let refused = Fake.iCloud([{ $0.method == "PUT" ? DAVResponse(status: 403) : nil }])
        let definite = await iCloudError {
            try await Fake.client(refused).put(url, body: "X", precondition: .create, messages: Fake.messages)
        }
        #expect(definite == .unavailable(.init(status: 403)))
    }

    @Test func aRedirectedWriteIsRefusedNotFollowed() async throws {
        let iCloud = Fake.iCloud([
            {
                $0.method == "PUT"
                    ? DAVResponse(status: 307, headers: ["location": Fake.calendar + "other.ics"]) : nil
            }
        ])
        let error = await iCloudError {
            try await Fake.client(iCloud).put(
                try Fake.url(Fake.event), body: "X", precondition: .create, messages: Fake.messages)
        }
        #expect(error == .unavailable(.init(status: 307, code: "WRITE_REDIRECTED")))
        #expect(iCloud.requests.filter { $0.method == "PUT" }.count == 1)
    }

    @Test(arguments: [
        "https://p42-caldav.icloud.com/999999/calendars/home/a.ics",
        "https://p42-caldav.icloud.com/123456/calendars/",
        "https://p42-caldav.icloud.com/123456/calendars/home/",
        "https://p42-caldav.icloud.com/123456/calendars/home",
        "https://p42-caldav.icloud.com/123456/calendars/home/sub/a.ics",
        "https://p42-caldav.icloud.com/123456/calendars/home/../../other/a.ics",
        "https://p42-caldav.icloud.com/123456/calendars/home/%2e%2e/a.ics",
        "https://p42-caldav.icloud.com/123456/calendars/home/a%2Fb.ics",
        "https://p42-caldav.icloud.com/123456/calendars/home//a.ics",
        "https://p42-caldav.icloud.com/123456/calendars/home/a.ics?x=1",
        "https://p42-caldav.icloud.com/123456/calendars/home/a.ics#x",
        "https://p42-caldav.icloud.com/123456/calendarsX/home/a.ics",
        "https://caldav.icloud.com/123456/calendars/home/a.ics",
        "https://evil.example.com/123456/calendars/home/a.ics",
    ])
    func writesOutsideOneResourceOfTheHomeSendNothing(address: String) async throws {
        let iCloud = Fake.iCloud([
            { $0.method == "PUT" || $0.method == "DELETE" ? DAVResponse(status: 204) : nil }
        ])
        let client = try Fake.client(iCloud)
        let url = try Fake.url(address)
        let put = await iCloudError {
            try await client.put(url, body: "X", precondition: .create, depth: 2, messages: Fake.messages)
        }
        let delete = await iCloudError {
            try await client.delete(url, etag: "e", depth: 2, messages: Fake.messages)
        }
        #expect(put == .refused("OUTSIDE"))
        #expect(delete == .refused("OUTSIDE"))
        #expect(iCloud.requests.allSatisfy { $0.method == "PROPFIND" })
    }

    @Test func withoutADepthAnyResourceUnderTheHomeMayBeWritten() async throws {
        let home = try Fake.url(Fake.home)
        try DAVURL.requireResource(try Fake.url(Fake.home + "card/a.vcf"), inside: home, refusal: "no")
        try DAVURL.requireResource(try Fake.url(Fake.home + "a.vcf"), inside: home, refusal: "no")
        #expect(throws: ICloudError.refused("no")) {
            try DAVURL.requireResource(
                try Fake.url(Fake.home + "a.vcf"), inside: home, depth: 2, refusal: "no")
        }
    }

    // MARK: Downloads

    private let attachment = "https://p42-caldav.icloud.com/123456/attachments/file.pdf"

    @Test func aDownloadMayHopToTheContentHostWithoutCredentials() async throws {
        let iCloud = FakeICloud(routes: [
            FakeICloud.route("GET", attachment, redirect("https://cvws.icloud-content.com/B/signed?o=1")),
            FakeICloud.route(
                "GET", "https://cvws.icloud-content.com/B/signed?o=1",
                redirect("https://cdn.icloud-content.com/final")),
            FakeICloud.route(
                "GET", "https://cdn.icloud-content.com/final",
                DAVResponse(
                    status: 200, headers: ["content-type": "application/pdf"], body: Data("%PDF".utf8))),
        ])
        let file = try await Fake.client(iCloud).download(try Fake.url(attachment), maxBytes: 100)
        #expect(file == DAVDownload(data: Data("%PDF".utf8), contentType: "application/pdf"))
        #expect(
            iCloud.requests.map { $0.headers["Authorization"] } == [FakeICloud.authorization, nil, nil])
        #expect(iCloud.requests.allSatisfy { $0.bodyLimit == 100 })
    }

    @Test func afterTheContentHostNothingGoesBackToICloud() async throws {
        let iCloud = FakeICloud(routes: [
            FakeICloud.route("GET", attachment, redirect("https://cvws.icloud-content.com/a")),
            FakeICloud.route(
                "GET", "https://cvws.icloud-content.com/a", redirect("https://caldav.icloud.com/b")),
        ])
        let error = await iCloudError {
            _ = try await Fake.client(iCloud).download(try Fake.url(attachment), maxBytes: 9)
        }
        #expect(error == .refused("Refusing to follow a redirect away from iCloud"))
        #expect(iCloud.requests.count == 2)
    }

    @Test func aDownloadDoesNotStartAtTheContentHostOrLeaveApple() async throws {
        let iCloud = FakeICloud(routes: [
            FakeICloud.route("GET", attachment, redirect("https://evil.example.com/a"))
        ])
        let client = try Fake.client(iCloud)
        let start = await iCloudError {
            _ = try await client.download(try Fake.url("https://cvws.icloud-content.com/a"), maxBytes: 9)
        }
        #expect(start == .refused("Refusing to send credentials to a host that is not iCloud"))
        let hop = await iCloudError { _ = try await client.download(try Fake.url(attachment), maxBytes: 9) }
        #expect(hop == .refused("Refusing to send credentials to a host that is not iCloud"))
        #expect(iCloud.requests.count == 1)
    }

    @Test func aDownloadOverTheLimitIsRefusedInTheServersWords() async throws {
        struct TooBig: DAVTransport {
            let declared: Int?
            func send(_ request: DAVRequest, timeout: Duration) async throws -> DAVResponse {
                throw DAVTransportError.bodyTooLarge(declared: declared)
            }
        }
        let url = try Fake.url(attachment)
        let limit = 10 * 1024 * 1024
        let declared = await iCloudError {
            _ = try await Fake.client(TooBig(declared: 12_582_912)).download(url, maxBytes: limit)
        }
        #expect(
            declared
                == .limitExceeded(
                    "The attachment is at least 12.0 MB, over the 10.0 MB limit, so it was not downloaded."))
        let unknown = await iCloudError {
            _ = try await Fake.client(TooBig(declared: nil)).download(url, maxBytes: 1536)
        }
        #expect(
            unknown
                == .limitExceeded(
                    "The attachment is too large, over the 1.5 KB limit, so it was not downloaded."))
    }
}

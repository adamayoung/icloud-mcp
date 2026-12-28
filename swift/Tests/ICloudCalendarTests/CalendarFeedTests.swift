import Foundation
import Synchronization
import Testing

@testable import ICloudCalendar

/// Answers feed requests from a list, in order, repeating the last one.
private final class ScriptedFeeds: FeedTransport {
    private let answers: [FeedResponse]
    private let calls = Mutex<[(URL, FeedLimits)]>([])

    init(_ answers: FeedResponse...) { self.answers = answers }

    var urls: [String] { calls.withLock { $0.map(\.0.absoluteString) } }
    var limits: [FeedLimits] { calls.withLock { $0.map(\.1) } }

    func get(_ url: URL, limits: FeedLimits) async throws(CalendarFeedError) -> FeedResponse {
        let index = calls.withLock { calls in
            calls.append((url, limits))
            return calls.count - 1
        }
        return answers[min(index, answers.count - 1)]
    }
}

/// The tests of `test/calendar/feed.test.ts`.
@Suite struct CalendarFeedTests {
    static let ics = "BEGIN:VCALENDAR\r\nVERSION:2.0\r\nEND:VCALENDAR\r\n"
    static let feed = FeedURL(href: "webcal://calendar.example.com/private-s3cr3t/basic.ics")

    private static func failure(_ transport: ScriptedFeeds) async -> String? {
        do {
            _ = try await FeedFetcher(transport: transport).fetch(feed)
            return nil
        } catch {
            return error.message
        }
    }

    @Test func turnsWebcalAndHTTPIntoHTTPS() {
        #expect(
            FeedFetcher.normalise("webcal://example.com/a.ics?x=1")?.absoluteString
                == "https://example.com/a.ics?x=1")
        #expect(
            FeedFetcher.normalise("webcals://example.com/a.ics")?.absoluteString
                == "https://example.com/a.ics")
        #expect(
            FeedFetcher.normalise("http://example.com:8080/a.ics")?.absoluteString
                == "https://example.com:8080/a.ics")
        #expect(
            FeedFetcher.normalise(" https://example.com/a.ics ")?.absoluteString
                == "https://example.com/a.ics")
    }

    @Test(arguments: ["file:///etc/passwd", "ftp://example.com/a.ics", "not a url", "", "https://"])
    func refusesOtherSchemesAndJunk(raw: String) {
        #expect(FeedFetcher.normalise(raw) == nil)
    }

    @Test(arguments: ["8.8.8.8", "142.250.180.14", "2607:f8b0:4004:c07::64"])
    func acceptsPublicAddresses(address: String) {
        #expect(PublicAddress.isPublic(address))
    }

    @Test(arguments: [
        "127.0.0.1", "10.1.2.3", "172.16.0.1", "172.31.255.255", "192.168.1.1", "169.254.169.254",
        "100.64.0.1",
        "0.0.0.0", "198.18.0.1", "224.0.0.1", "255.255.255.255", "::1", "::", "fe80::1", "fd00::1", "ff02::1",
        "2001:db8::1", "64:ff9b::7f00:1", "::ffff:127.0.0.1", "::ffff:10.0.0.1", "not-an-ip", "fe80::1%eth0",
    ])
    func refusesPrivateLoopbackLinkLocalMetadataAndMappedAddresses(address: String) {
        #expect(!PublicAddress.isPublic(address))
    }

    @Test func keepsTheEdgesOfABlockedRangeRight() {
        #expect(PublicAddress.isPublic("172.32.0.1"))
        #expect(PublicAddress.isPublic("100.128.0.1"))
        #expect(PublicAddress.isPublic("::ffff:8.8.8.8"))
    }

    @Test func redactsTheFeedAddressEverywhereButHref() {
        #expect(Self.feed.href.contains("s3cr3t"))
        #expect(!"\(Self.feed)".contains("s3cr3t"))
        #expect(!String(reflecting: Self.feed).contains("s3cr3t"))
        var dumped = ""
        dump(Self.feed, to: &dumped)
        #expect(!dumped.contains("s3cr3t"))
    }

    @Test(arguments: [
        "https://127.0.0.1/a.ics", "https://169.254.169.254/", "https://[::1]/", "https://localhost:1/a.ics",
    ])
    func theRealTransportRefusesPrivateAddressesWithoutConnecting(address: String) async throws {
        let url = try #require(URL(string: address))
        await #expect(throws: CalendarFeedError.notPublic) {
            try await PublicFeedTransport().get(url, limits: FeedLimits(timeout: .seconds(1), maxBytes: 1024))
        }
    }

    @Test func fetchesOverHTTPSAndReturnsTheText() async throws {
        let transport = ScriptedFeeds(FeedResponse(status: 200, body: Self.ics))
        #expect(try await FeedFetcher(transport: transport).fetch(Self.feed) == Self.ics)
        #expect(transport.urls == ["https://calendar.example.com/private-s3cr3t/basic.ics"])
    }

    @Test func followsRedirectsUpgradingHTTPHops() async throws {
        let transport = ScriptedFeeds(
            FeedResponse(status: 302, location: "http://cdn.example.net/x.ics"),
            FeedResponse(status: 301, location: "/y.ics"),
            FeedResponse(status: 200, body: Self.ics))
        #expect(try await FeedFetcher(transport: transport).fetch(Self.feed) == Self.ics)
        #expect(
            transport.urls == [
                "https://calendar.example.com/private-s3cr3t/basic.ics", "https://cdn.example.net/x.ics",
                "https://cdn.example.net/y.ics",
            ])
    }

    @Test func refusesRedirectsToOtherSchemesAndEndlessRedirects() async {
        let toFile = ScriptedFeeds(FeedResponse(status: 302, location: "file:///etc/passwd"))
        #expect(await Self.failure(toFile)?.contains("usable https URL") == true)
        #expect(toFile.urls.count == 1)

        let loop = ScriptedFeeds(FeedResponse(status: 302, location: "https://a.example.com/"))
        #expect(await Self.failure(loop)?.contains("Too many redirects") == true)
        #expect(loop.urls.count == 6)

        #expect(
            await Self.failure(ScriptedFeeds(FeedResponse(status: 302)))?.contains("redirected nowhere")
                == true)
    }

    @Test func reportsHTTPErrorsAndOtherContentWithoutTheAddress() async {
        for transport in [
            ScriptedFeeds(FeedResponse(status: 404)),
            ScriptedFeeds(FeedResponse(status: 200, body: "<html>Sign in</html>")),
        ] {
            let message = await Self.failure(transport)
            #expect(message != nil)
            #expect(message?.contains("s3cr3t") == false)
            #expect(message?.contains("example.com") == false)
        }
    }

    @Test(arguments: [
        "https://Feeds.EXAMPLE.com/cal.ics", "https://feeds.example.com:8443/cal.ics",
        "https://feeds%2Eexample.com/cal.ics", "https://b\u{FC}cher.example/cal.ics",
    ])
    func pinsTheCheckedAddressUnderEverySpellingOfTheHost(_ address: String) throws {
        let url = try #require(URL(string: address))
        let host = try #require(url.host(percentEncoded: false))
        let names = PublicFeedTransport.pinnedNames(for: url, host: host)
        // What the HTTP client looks the pin up by: the host of the address as text, read again.
        let clientReads = try #require(URL(string: url.absoluteString)?.host)
        #expect(names.contains(clientReads))
        #expect(names.contains(host.lowercased()))
    }

    @Test func passesSizeAndTimeLimitsToEveryRequest() async throws {
        let transport = ScriptedFeeds(FeedResponse(status: 200, body: Self.ics))
        let limits = FeedLimits(timeout: .milliseconds(5), maxBytes: 10)
        _ = try await FeedFetcher(transport: transport, limits: limits).fetch(Self.feed)
        #expect(transport.limits == [limits])
    }
}

/// `parseInstant` of `test/calendar/time.test.ts`, and what JavaScript's `Date.parse` makes of times
/// with a zone.
@Suite struct CalendarTimeTests {
    static func utc(_ text: String, in zone: String = "UTC") -> String? {
        CalendarTime.instant(text, in: zone).map(CalendarTime.utcText)
    }

    @Test func readsToolArguments() {
        #expect(Self.utc("2026-12-03") == "2026-12-03T00:00:00.000Z")
        #expect(Self.utc("2026-12-03", in: "America/New_York") == "2026-12-03T05:00:00.000Z")
        #expect(Self.utc("2026-12-03T09:30", in: "Europe/Paris") == "2026-12-03T08:30:00.000Z")
        #expect(Self.utc(" 2026-12-03T09:30:15.75 ", in: "Europe/Paris") == "2026-12-03T08:30:15.000Z")
        #expect(Self.utc("2026-12-03T09:30:00Z", in: "Europe/Paris") == "2026-12-03T09:30:00.000Z")
        #expect(Self.utc("2026-12-03T09:30:00-08:00") == "2026-12-03T17:30:00.000Z")
    }

    @Test(arguments: [
        ("2026-02-30T00:00:00Z", "2026-03-02T00:00:00.000Z"),
        ("2026-12-03T09:00+0100", "2026-12-03T08:00:00.000Z"),
        ("2026-12-03T09:00:00z", "2026-12-03T09:00:00.000Z"),
        ("2026-12-03T24:00:00Z", "2026-12-04T00:00:00.000Z"),
        ("2026-12-03T09:00:00.123456+01:00", "2026-12-03T08:00:00.123Z"),
        ("+002026-12-03T09:00Z", "2026-12-03T09:00:00.000Z"),
        ("2026-04-31T09:00Z", "2026-05-01T09:00:00.000Z"),
    ])
    func readsTimesWithAZoneAsJavaScriptDoes(text: String, expected: String) {
        #expect(Self.utc(text) == expected)
    }

    @Test(arguments: [
        "next tuesday", "2026-13-45", "2026-02-30T10:00", "2026-12-03T24:00", "2026-12-03T9:00Z",
        "2026-12-03T09:00:61Z", "2026-13-03T09:00Z", "2026-12-03T09Z", "2026-12-03T09:00:00 Z",
        "2026-12-03T09:00:00+01", "2026-12-03T25:00:00Z", "2026-12-03T24:00:01Z", "2026-12-03T09:60Z",
        "20261203T090000Z", "2026-12-32T09:00Z", "2026-12-03Z", "2026-12-03t09:00:00Z", "",
    ])
    func refusesWhatIsNotADateOrTime(text: String) {
        #expect(CalendarTime.instant(text, in: "UTC") == nil)
    }

    @Test func writesInstants() throws {
        let instant = try #require(CalendarTime.instant("2026-12-03T09:00:00.250Z", in: "UTC"))
        #expect(CalendarTime.text(instant, in: "Europe/Paris") == "2026-12-03T10:00:00+01:00")
        #expect(CalendarTime.utcText(instant) == "2026-12-03T09:00:00.250Z")
        #expect(CalendarTime.eventText(instant) == "2026-12-03T09:00:00.250Z")
        #expect(CalendarTime.eventText(instant.addingTimeInterval(-0.25)) == "2026-12-03T09:00:00Z")
    }
}

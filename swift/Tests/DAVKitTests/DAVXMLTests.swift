import DAVKit
import DAVTestSupport
import Foundation
import Testing

@Suite struct DAVXMLTests {
    private let base = URL(string: "https://p42-caldav.icloud.com/123456/calendars/")

    private func parse(_ inner: String) throws -> DAVMultistatus {
        let url = try #require(base)
        return try #require(DAVMultistatus.parse(Data(FakeICloud.multistatus(inner).utf8), from: url))
    }

    @Test func keepsOnlyPropertiesThatWereFound() throws {
        let answer = try parse(
            """
            <response>
              <href>/123456/calendars/home/</href>
              <propstat><prop>
                <resourcetype><collection/><cal:calendar/></resourcetype>
                <displayname>Shared &amp; Work</displayname>
                <calendar-color xmlns="http://apple.com/ns/ical/" symbolic-color="custom">#34AADCFF</calendar-color>
                <cal:supported-calendar-component-set><cal:comp name="VEVENT"/></cal:supported-calendar-component-set>
              </prop><status>HTTP/1.1 200 OK</status></propstat>
              <propstat><prop><getctag/></prop><status>HTTP/1.1 404 Not Found</status></propstat>
            </response>
            <response><propstat><prop><displayname>No href</displayname></prop></propstat></response>
            """)
        #expect(answer.responses.count == 1)
        let response = answer.responses[0]
        #expect(
            answer.url(of: response)?.absoluteString == "https://p42-caldav.icloud.com/123456/calendars/home/"
        )
        #expect(response.text("displayname") == "Shared & Work")
        #expect(response.property("getctag") == nil)
        #expect(response.text("getctag") == nil)
        #expect(response.property("resourcetype")?.has("calendar") == true)
        #expect(
            response.property("resourcetype")?.first("calendar")?.namespace == "urn:ietf:params:xml:ns:caldav"
        )
        #expect(response.property("resourcetype")?.text == nil)
        #expect(response.text("calendar-color") == "#34AADCFF")
        #expect(response.property("calendar-color")?.attributes["symbolic-color"] == "custom")
        #expect(
            response.property("supported-calendar-component-set")?.all("comp").map { $0.attributes["name"] }
                == ["VEVENT"])
        #expect(response.status == nil)
    }

    @Test func anEmptyMultistatusHasNoResponses() throws {
        let body = Data("<multistatus xmlns=\"DAV:\"/>".utf8)
        let url = try #require(base)
        let answer = try #require(DAVMultistatus.parse(body, from: url))
        #expect(answer.responses.isEmpty)
        #expect(answer.syncToken == nil)
    }

    @Test func otherDocumentsAreNotMultistatus() throws {
        let url = try #require(base)
        #expect(DAVMultistatus.parse(Data("<html><body>Sign in</body></html>".utf8), from: url) == nil)
        #expect(DAVMultistatus.parse(Data("<multistatus><response>".utf8), from: url) == nil)
        #expect(DAVMultistatus.parse(Data(), from: url) == nil)
    }

    @Test func decodesICloudsEscapedCarriageReturnsAndCDATA() throws {
        let answer = try parse(
            "<response><href>/a.vcf</href>"
                + FakeICloud.ok(
                    "<card:address-data>BEGIN:VCARD&#13;\nFN:Zo&#xEB; &lt;Z&gt;&#13;\nEND:VCARD&#13;\n</card:address-data>"
                        + "<cal:calendar-data><![CDATA[BEGIN:VCALENDAR\nSUMMARY:a <b> & c\nEND:VCALENDAR]]></cal:calendar-data>"
                )
                + "</response>")
        #expect(answer.responses[0].text("address-data") == "BEGIN:VCARD\r\nFN:Zoë <Z>\r\nEND:VCARD")
        #expect(
            answer.responses[0].text("calendar-data") == "BEGIN:VCALENDAR\nSUMMARY:a <b> & c\nEND:VCALENDAR")
    }

    @Test func neverReadsAnExternalEntity() throws {
        let secret = FileManager.default.temporaryDirectory.appendingPathComponent(
            "dav-xxe-\(UUID().uuidString)")
        try Data("TOP-SECRET".utf8).write(to: secret)
        defer { try? FileManager.default.removeItem(at: secret) }
        let body = """
            <?xml version="1.0"?>
            <!DOCTYPE multistatus [<!ENTITY xxe SYSTEM "\(secret.absoluteString)">]>
            <multistatus xmlns="DAV:"><response><href>/a</href>\(FakeICloud.ok("<displayname>&xxe;</displayname>"))</response></multistatus>
            """
        let url = try #require(base)
        let answer = DAVMultistatus.parse(Data(body.utf8), from: url)
        #expect(answer?.responses.first?.text("displayname")?.contains("TOP-SECRET") != true)
    }

    @Test func refusesDocumentsNestedTooDeep() throws {
        let deep = String(repeating: "<a>", count: 200) + String(repeating: "</a>", count: 200)
        #expect(DAVXMLElement.parse(Data(deep.utf8)) == nil)
    }

    @Test func readsResponseStatusLines() throws {
        let answer = try parse(
            """
            <response><href>/a</href><status>HTTP/1.1 404 Not Found</status></response>
            <response><href>/b</href><status>HTTP/2 200</status></response>
            <response><href>/c</href><status>nonsense</status></response>
            """)
        #expect(answer.responses.map(\.status) == [404, 200, nil])
    }

    @Test func resolvesHrefsToOneSpelling() throws {
        let url = try #require(base)
        func resolve(_ href: String) -> String? { DAVURL.resolve(href, against: url)?.absoluteString }
        #expect(resolve("/1/principal/") == "https://p42-caldav.icloud.com/1/principal/")
        #expect(resolve("https://P42-CalDAV.iCloud.com:443/1/") == "https://p42-caldav.icloud.com/1/")
        #expect(resolve("https://p42-caldav.icloud.com:8443/1/") == "https://p42-caldav.icloud.com:8443/1/")
        #expect(
            resolve(" home/a%20b.ics\n") == "https://p42-caldav.icloud.com/123456/calendars/home/a%20b.ics")
        #expect(DAVURL.collection(url) == url)
        let plain = try #require(URL(string: "https://x.icloud.com/a"))
        #expect(DAVURL.collection(plain).absoluteString == "https://x.icloud.com/a/")
        let file = try #require(URL(string: "https://x.icloud.com/a/b.ics"))
        let withPort = try #require(URL(string: "https://p42-caldav.icloud.com:443/a/"))
        #expect(DAVURL.host(of: withPort) == "p42-caldav.icloud.com")
        let local = try #require(URL(string: "http://127.0.0.1:8080/a/"))
        #expect(DAVURL.host(of: local) == "127.0.0.1:8080")
        #expect(DAVURL.parent(of: file)?.absoluteString == "https://x.icloud.com/a/")
    }

    @Test func escapesRequestText() {
        #expect(davEscapeXML("a<b>&'\"é") == "a&#60;b&#62;&#38;&#39;&#34;é")
    }
}

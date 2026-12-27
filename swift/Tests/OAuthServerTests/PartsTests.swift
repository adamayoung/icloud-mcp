import Foundation
import Testing

@testable import OAuthServer

@Suite struct WebURLTests {
    @Test func splitsAURLAsABrowserDoes() throws {
        let url = try #require(WebURL("HTTPS://App.Example.com:443/cb?tenant=a+b#top"))
        #expect(url.scheme == "https")
        #expect(url.hostname == "app.example.com")
        #expect(url.port == nil)
        #expect(url.origin == "https://app.example.com")
        #expect(url.pathname == "/cb")
        #expect(url.query == "tenant=a+b")
        #expect(url.fragment == "top")
        #expect(url.href == "https://app.example.com/cb?tenant=a+b#top")

        #expect(WebURL("http://localhost:3118")?.href == "http://localhost:3118/")
        #expect(WebURL("http://[::1]:3118/callback")?.host == "[::1]:3118")
        #expect(WebURL("http://[::1]/")?.isLoopback == true)
        #expect(WebURL("http://LOCALHOST:80/x")?.host == "localhost")
        #expect(WebURL("http://localhost:/x")?.host == "localhost")
    }

    @Test(arguments: [
        "", "nope", "localhost:3000", "ftp://localhost/", "custom:/callback", "http://", "http:///path",
        "http://user@localhost/", "http://user:pass@localhost/", "http://local host/",
        "http://localhost:99999/",
        "http://localhost:port/", "http://[::1/", "http://[::1]x/", "http://exa_mple.com/",
        "http://localhost/a b",
        "http://localhost\\@evil.example/", "http://localhost/\u{0}",
    ])
    func refusesWhatItCannotReadPlainly(_ text: String) {
        #expect(WebURL(text) == nil)
    }

    @Test func setsQueryParametersAsSearchParamsDoes() throws {
        var url = try #require(WebURL("https://app.example.com/cb?tenant=a+b&x=%7E&code=old&code=older"))
        url.setQuery(["code": "new", "state": "a b&c=d/é", "iss": "https://mcp.example.com/"])
        #expect(
            url.href
                == "https://app.example.com/cb?tenant=a+b&x=%7E&code=new&state=a+b%26c%3Dd%2F%C3%A9"
                + "&iss=https%3A%2F%2Fmcp.example.com%2F"
        )
        var bare = try #require(WebURL("http://127.0.0.1:5000"))
        bare.setQuery(["state": ""])
        #expect(bare.href == "http://127.0.0.1:5000/?state=")
    }

    @Test func readsFormFields() {
        let form = FormFields("a=1&b=x+y%21&b=2&c&=empty&bad=%zz%41")
        guard case .text("1") = form["a"], case .list = form["b"], case .text("") = form["c"],
            case .missing = form["d"], case .text("%zzA") = form["bad"]
        else {
            Issue.record("fields were not read as Express reads them")
            return
        }
        #expect(FormFields("").isEmpty)
    }
}

@Suite struct RequestLimiterTests {
    @Test func countsPerKeyInAFixedWindow() {
        let limiter = RequestLimiter(limit: 2, windowSeconds: 900)
        let start = Date(timeIntervalSince1970: 1_796_299_200)
        #expect(limiter.hit("a", now: start).remaining == 1)
        let second = limiter.hit("a", now: start.addingTimeInterval(100.5))
        #expect(second.allowed)
        #expect(second.remaining == 0)
        #expect(second.resetSeconds == 800)
        #expect(!limiter.hit("a", now: start.addingTimeInterval(899)).allowed)
        #expect(limiter.hit("b", now: start.addingTimeInterval(899)).allowed)
        // The window ends 900 seconds after its first request, whatever came later.
        let fresh = limiter.hit("a", now: start.addingTimeInterval(900))
        #expect(fresh.allowed)
        #expect(fresh.remaining == 1)
        #expect(fresh.resetSeconds == 900)
    }

    @Test func staysBounded() {
        let limiter = RequestLimiter(limit: 1, windowSeconds: 900, maxEntries: 3)
        let start = Date(timeIntervalSince1970: 1_796_299_200)
        for key in ["a", "b", "c", "d", "e", "f", "g"] { #expect(limiter.hit(key, now: start).allowed) }
        // Forgetting under pressure only ever lets a request through; it never blocks one.
        #expect(limiter.hit("h", now: start).allowed)
    }
}

@Suite struct JSONTextTests {
    @Test func writesWhatJSONStringifyWrites() {
        let value = JSONText.object([
            (key: "text", value: .string("a\"b\\c/d\n\t\u{01}é🎉\u{2028}")),
            (key: "list", value: .array([.number(-1), .bool(true), .null, .array([]), .object([])])),
        ])
        #expect(value.compact == #"{"text":"a\"b\\c/d\n\t\u0001é🎉\#u{2028}","list":[-1,true,null,[],{}]}"#)
        #expect(
            JSONText.array([.object([(key: "a", value: .strings(["b"]))])]).pretty
                == "[\n  {\n    \"a\": [\n      \"b\"\n    ]\n  }\n]")
        #expect(JSONText.object(dropping: ["a": .number(1), "b": nil]).compact == #"{"a":1}"#)
    }
}

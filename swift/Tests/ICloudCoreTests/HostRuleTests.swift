import Foundation
import ICloudCore
import Testing

@Suite struct HostRuleTests {
    @Test(arguments: [
        "https://caldav.icloud.com/", "https://p42-contacts.icloud.com:443/123/carddavhome/",
        "https://icloud.com/", "HTTPS://CalDAV.iCloud.com/x",
    ])
    func allowsICloudOverHTTPS(_ url: String) throws {
        #expect(HostRule.iCloud.allowsCredentials(to: try #require(URL(string: url))))
    }

    @Test(arguments: [
        "http://caldav.icloud.com/", "https://icloud.com.example.com/", "https://example.com/icloud.com",
        "https://noticloud.com/", "https://caldav.icloud.com.evil.example/",
        "https://user@caldav.icloud.com/",
        "https://icloud.com@example.com/", "https://p1.icloud-content.com/", "https://127.0.0.1/",
        "webcal://caldav.icloud.com/", "https://.icloud.com/", "https://a_b.icloud.com/",
    ])
    func refusesEverythingElse(_ url: String) throws {
        let url = try #require(URL(string: url))
        #expect(!HostRule.iCloud.allowsCredentials(to: url))
        #expect(throws: ICloudError.self) { try HostRule.iCloud.requireCredentialed(url) }
    }

    @Test func knowsTheContentHost() {
        #expect(HostRule.isICloudContentHost("cvws.icloud-content.com"))
        #expect(!HostRule.isICloudContentHost("icloud-content.com.example.com"))
        #expect(!HostRule.isICloudHost("cvws.icloud-content.com"))
    }

    @Test func productionEndpointsAreICloud() {
        let endpoints = ICloudEndpoints.production
        #expect(endpoints.hostRule.allowsCredentials(to: endpoints.calDAV))
        #expect(endpoints.hostRule.allowsCredentials(to: endpoints.cardDAV))
        #expect(endpoints.imapHost == "imap.mail.me.com")
        #expect(endpoints.imapPort == 993)
    }

    #if DEBUG
        @Test func aTestServerRuleAllowsOnlyThatOrigin() throws {
            let base = try #require(URL(string: "http://127.0.0.1:8123/"))
            let endpoints = ICloudEndpoints.testing(dav: base)
            #expect(
                endpoints.hostRule.allowsCredentials(
                    to: try #require(URL(string: "http://127.0.0.1:8123/a/b"))))
            #expect(
                !endpoints.hostRule.allowsCredentials(to: try #require(URL(string: "http://127.0.0.1:8124/")))
            )
            #expect(
                !endpoints.hostRule.allowsCredentials(
                    to: try #require(URL(string: "https://caldav.icloud.com/"))))
        }
    #endif
}

@Suite struct ChangeTests {
    @Test func appliesToTheCurrentValue() {
        #expect(Change<String>.keep.applied(to: "a") == "a")
        #expect(Change<String>.clear.applied(to: "a") == nil)
        #expect(Change.set("b").applied(to: "a") == "b")
        #expect(Change<String>.keep.isKeep)
    }
}

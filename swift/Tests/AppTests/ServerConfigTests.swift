import Foundation
import OAuthServer
import ServerSupport
import Testing

@testable import App

@Suite struct ServerConfigTests {
    static let key = Data(repeating: 7, count: 32)
    static let signIn = [
        "PUBLIC_URL": "https://mcp.example.com", "OAUTH_TOKEN_KEY": key.base64EncodedString(),
    ]

    @Test func defaultsSuitAContainer() throws {
        let config = try ServerConfig(environment: [:])
        #expect(config.host == "0.0.0.0")
        #expect(config.port == 3000)
        #expect(config.logLevel == .info)
        #expect(config.allowedHosts.isEmpty)
        #expect(config.allowedAppleIDs.isEmpty)
        #expect(config.authFailureLimit == 10)
        #expect(config.authFailureWindow == 900)
        #expect(config.callWindows[.read] == [.perMinute(120), .perHour(1500)])
        #expect(config.callWindows[.write] == [.perMinute(30), .perHour(300)])
        #expect(config.callWindows[.login] == [.perMinute(10), .perHour(60)])
        #expect(config.trustedProxy == .loopback)
        #expect(config.signIn == nil)
    }

    @Test func listsAreSplitAndEmptyValuesAreUnset() throws {
        let config = try ServerConfig(environment: [
            "PORT": "", "ALLOWED_HOSTS": "mcp.example.com, localhost,", "ALLOWED_APPLE_IDS": "Me@iCloud.com",
            "AUTH_FAILURE_WINDOW_SECONDS": "60", "WRITE_CALLS_PER_MINUTE": "5", "TRUST_PROXY": "1",
        ])
        #expect(config.port == 3000)
        #expect(config.allowedHosts == ["mcp.example.com", "localhost"])
        #expect(config.allowedAppleIDs == ["me@icloud.com"])
        #expect(config.authFailureWindow == 60)
        #expect(config.callWindows[.write] == [.perMinute(5), .perHour(300)])
        #expect(config.trustedProxy == .hops(1))
    }

    @Test(arguments: [
        ("PORT", "abc"), ("PORT", "0"), ("LOG_LEVEL", "loud"), ("WRITE_CALLS_PER_HOUR", "0"),
        ("TRUST_PROXY", "true"), ("TRUST_PROXY", "11"), ("OAUTH_ACCESS_TOKEN_TTL_SECONDS", "59"),
        ("OAUTH_REFRESH_TOKEN_TTL_SECONDS", "7776001"),
    ])
    func badValuesAreNamed(name: String, value: String) {
        #expect(message(from: [name: value])?.contains(name) == true)
    }

    @Test func signInNeedsBothOfItsSettings() {
        for name in Self.signIn.keys {
            #expect(message(from: Self.signIn.filter { $0.key == name })?.contains("both") == true)
        }
    }

    @Test func signInHasDefaults() throws {
        let signIn = try #require(try ServerConfig(environment: Self.signIn).signIn)
        #expect(signIn.oauth.publicOrigin == "https://mcp.example.com")
        #expect(signIn.tokenKey == Self.key)
        #expect(signIn.oauth.accessTokenLifetimeSeconds == 3600)
        #expect(signIn.oauth.refreshTokenLifetimeSeconds == 30 * 86_400)
        #expect(signIn.oauth.redirectURIs == ["https://claude.ai/api/mcp/auth_callback"])
    }

    @Test func moreCallbacksCanBeAllowed() throws {
        let more = ["OAUTH_REDIRECT_URIS": "https://app.example.com/callback"]
        let config = try ServerConfig(environment: Self.signIn.merging(more) { $1 })
        #expect(config.signIn?.oauth.redirectURIs.last == "https://app.example.com/callback")
        let plain = Self.signIn.merging(["OAUTH_REDIRECT_URIS": "http://app.example.com/callback"]) { $1 }
        #expect(message(from: plain)?.contains("OAUTH_REDIRECT_URIS") == true)
    }

    @Test(arguments: [
        ("http://mcp.example.com", "https"), ("https://mcp.example.com/mcp", "origin"),
        ("https://mcp.example.com?a=b", "origin"), ("mcp.example.com", "PUBLIC_URL"),
    ])
    func publicURLIsASecureOrigin(url: String, says: String) {
        #expect(message(from: Self.signIn.merging(["PUBLIC_URL": url]) { $1 })?.contains(says) == true)
    }

    @Test(arguments: ["http://localhost:3000", "http://127.0.0.1:3000/", "https://MCP.example.com/"])
    func usablePublicURLs(url: String) throws {
        let config = try ServerConfig(environment: Self.signIn.merging(["PUBLIC_URL": url]) { $1 })
        let origin = url.lowercased().replacing(/\/$/, with: "")
        #expect(config.signIn?.oauth.publicOrigin == origin)
    }

    @Test func aBadKeyIsNotRepeated() throws {
        let short = Data(repeating: 1, count: 16).base64EncodedString()
        for key in [
            short, "not base64 at all!", "@Microsoft.KeyVault(SecretUri=https://vault.example.com/k)",
        ] {
            let text = try #require(message(from: Self.signIn.merging(["OAUTH_TOKEN_KEY": key]) { $1 }))
            #expect(text.contains("OAUTH_TOKEN_KEY"))
            #expect(!text.contains(key))
        }
    }

    @Test func aKeyMayLackItsPadding() throws {
        let key = Self.key.base64EncodedString().replacing("=", with: "") + "\n"
        let config = try ServerConfig(environment: Self.signIn.merging(["OAUTH_TOKEN_KEY": key]) { $1 })
        #expect(config.signIn?.tokenKey == Self.key)
    }

    private func message(from environment: [String: String]) -> String? {
        do {
            _ = try ServerConfig(environment: environment)
            return nil
        } catch {
            return error.message
        }
    }
}

@Suite struct ClientAddressTests {
    @Test(arguments: [
        // Only a proxy on this machine may name the client.
        (ServerConfig.TrustedProxy.loopback, "127.0.0.1", Optional("203.0.113.7"), "203.0.113.7"),
        (.loopback, "::1", "203.0.113.7", "203.0.113.7"),
        (.loopback, "::ffff:127.0.0.1", "203.0.113.7", "203.0.113.7"),
        (.loopback, "198.51.100.1", "203.0.113.7", "198.51.100.1"),
        (.loopback, "127.0.0.1", nil, "127.0.0.1"),
        // What the caller wrote itself is on the left, and is ignored.
        (.loopback, "127.0.0.1", "1.1.1.1, 203.0.113.7", "203.0.113.7"),
        (.loopback, "127.0.0.1", "203.0.113.7, 127.0.0.1", "203.0.113.7"),
        (.hops(1), "169.254.1.1", "1.1.1.1, 203.0.113.7:51234", "203.0.113.7"),
        (.hops(1), "169.254.1.1", "[2001:db8::1]:51234", "2001:db8::1"),
        (.hops(1), "169.254.1.1", "2001:db8::1", "2001:db8::1"),
        (.hops(2), "169.254.1.1", "203.0.113.7, 10.0.0.1", "203.0.113.7"),
        (.hops(3), "169.254.1.1", "203.0.113.7", "203.0.113.7"),
        (.hops(0), "198.51.100.1", "203.0.113.7", "198.51.100.1"),
    ])
    func clientAddress(proxy: ServerConfig.TrustedProxy, peer: String, forwarded: String?, client: String) {
        #expect(proxy.clientAddress(peer: peer, forwardedFor: forwarded) == client)
    }
}

import Foundation
import ICloudCore
import OAuthServer
import ServerSupport
import TestSupport
import Testing

// The TypeScript flow tests (test/oauth/flow.test.ts), against the Swift endpoints. The ones
// about `/mcp` itself (the Bearer challenge, Basic auth beside OAuth) belong to `App`.

@Suite struct OAuthDiscovery {
    @Test func namesTheMetadataURLForTheBearerChallenge() throws {
        let server = try Harness().server
        #expect(server.resourceMetadataURL == "\(Harness.base)/.well-known/oauth-protected-resource/mcp")
        #expect(server.issuer == "\(Harness.base)/")
        #expect(server.resource == Harness.resource)
    }

    @Test func servesRFC9728MetadataNamingTheMCPURLAndThisIssuer() async throws {
        let harness = try Harness()
        for path in ["/.well-known/oauth-protected-resource/mcp", "/.well-known/oauth-protected-resource"] {
            let response = try #require(await harness.get(path))
            #expect(response.status == 200)
            #expect(try Harness.json(response, "resource") == Harness.resource)
            let body = try JSONSerialization.jsonObject(with: response.body) as? [String: Any]
            #expect(body?["authorization_servers"] as? [String] == ["\(Harness.base)/"])
        }
    }

    @Test func servesRFC8414MetadataWithS256PKCEDCRAndPublicClients() async throws {
        let harness = try Harness()
        let response = try #require(await harness.get("/.well-known/oauth-authorization-server"))
        #expect(response.status == 200)
        let body = try #require(try JSONSerialization.jsonObject(with: response.body) as? [String: Any])
        #expect(body["issuer"] as? String == "\(Harness.base)/")
        #expect(body["authorization_endpoint"] as? String == "\(Harness.base)/authorize")
        #expect(body["token_endpoint"] as? String == "\(Harness.base)/token")
        #expect(body["registration_endpoint"] as? String == "\(Harness.base)/register")
        #expect(body["code_challenge_methods_supported"] as? [String] == ["S256"])
        #expect(body["grant_types_supported"] as? [String] == ["authorization_code", "refresh_token"])
        #expect((body["token_endpoint_auth_methods_supported"] as? [String])?.contains("none") == true)
        // RFC 9207: ChatGPT only uses its stable callback URL for servers that send `iss`.
        #expect(body["authorization_response_iss_parameter_supported"] as? Bool == true)
    }

    @Test func answersOnlyItsOwnPaths() async throws {
        let harness = try Harness()
        for path in [
            "/authorize", "/token", "/register", "/login", "/Authorize/",
            "/.well-known/oauth-authorization-server",
        ] {
            #expect(harness.server.handles(path: path), "\(path)")
        }
        for path in [
            "/", "/mcp", "/healthz", "/authorize/x", "/.well-known/oauth-authorization-server/x", "/login2",
        ] {
            #expect(!harness.server.handles(path: path), "\(path)")
            #expect(await harness.get(path) == nil, "\(path)")
        }
    }
}

@Suite struct OAuthClientRegistration {
    @Test func registersClaudesCallbackAndLoopbackRedirectsAsPublicClients() async throws {
        let harness = try Harness()
        let response = try await harness.register([Harness.claude, "http://localhost:3118/callback"])
        #expect(response.status == 201)
        let clientID = try Harness.json(response, "client_id")
        #expect(clientID.wholeMatch(of: /[A-Za-z0-9_-]+/) != nil)
        #expect(!response.text.contains("client_secret"))
        #expect(try Harness.json(response, "token_endpoint_auth_method") == "none")
        #expect(try await harness.register(["http://127.0.0.1/callback"]).status == 201)
    }

    @Test(arguments: [
        "https://evil.example.com/callback",
        "http://claude.ai/api/mcp/auth_callback",
        "https://claude.ai/api/mcp/auth_callback/../x",
        "http://localhost.evil.com/callback",
    ])
    func refusesAnyOtherRedirectURI(_ uri: String) async throws {
        let response = try await Harness().register([uri])
        #expect(response.status == 400)
        #expect(try Harness.json(response, "error") == "invalid_client_metadata")
    }

    @Test func allowsExtraRedirectURIsExactly() async throws {
        let harness = try Harness(extraRedirectURIs: [
            "https://app.example.com/cb", "https://other.example.org/oauth/callback",
        ])
        #expect(try await harness.register(["https://app.example.com/cb"]).status == 201)
        #expect(try await harness.register(["https://other.example.org/oauth/callback"]).status == 201)
        #expect(try await harness.register(["https://app.example.com/cb2"]).status == 400)
    }

    @Test func refusesAForgedClientIDAtAuthorize() async throws {
        let response = try await Harness().authorize("forged")
        #expect(response.status == 400)
        #expect(try Harness.json(response, "error") == "invalid_client")
    }

    @Test func refusesARedirectURITheClientDidNotRegister() async throws {
        let harness = try Harness()
        let client = try await harness.clientID()
        let response = try await harness.authorize(client, ["redirect_uri": "http://localhost:1/callback"])
        #expect(response.status == 400)
    }

    @Test func aClientWhoseRedirectLeftTheConfigurationCanNoLongerBeUsed() async throws {
        let before = try Harness(extraRedirectURIs: ["https://app.example.com/cb"])
        let client = try await before.clientID(["https://app.example.com/cb"])
        #expect(
            try await before.authorize(client, ["redirect_uri": "https://app.example.com/cb"]).status == 200)
        let after = try Harness()
        let response = try await after.authorize(client, ["redirect_uri": "https://app.example.com/cb"])
        #expect(try Harness.json(response, "error") == "invalid_client")
    }
}

@Suite struct OAuthSignIn {
    @Test func showsASignInPageThatNamesTheDestinationAndCannotBeFramed() async throws {
        let page = try await Harness().signIn().page
        #expect(page.status == 200)
        #expect(page.text.contains("claude.ai"))
        #expect(page.text.contains(#"name="app_password""#))
        let policy = try #require(page.header("Content-Security-Policy"))
        #expect(policy.contains("frame-ancestors 'none'"))
        #expect(policy.contains("form-action 'self' https://claude.ai"))
        #expect(page.header("X-Frame-Options") == "DENY")
        #expect(page.header("Cache-Control") == "no-store")
    }

    @Test func redirectsToTheClientWithACodeStateAndIssuerAfterICloudAccepts() async throws {
        let harness = try Harness()
        let login = try await harness.signIn().login
        #expect(login.status == 303)
        #expect(Harness.locationWithoutQuery(login) == Harness.claude)
        #expect(try Harness.locationParameter(login, "state") == "xyz")
        #expect(try Harness.locationParameter(login, "iss") == "\(Harness.base)/")
        #expect(try Harness.locationParameter(login, "code").wholeMatch(of: /[A-Za-z0-9_-]+/) != nil)
        #expect(login.header("Location")?.contains(FakeICloud.password) == false)
        #expect(harness.icloud.calls == 1)
    }

    @Test func showsAnErrorAndCountsAFailureWhenICloudRejectsThePassword() async throws {
        let harness = try Harness()
        let first = try await harness.signIn(password: "wrong-pass-word-xxxx").login
        #expect(first.status == 401)
        #expect(first.text.contains("iCloud didn&#39;t accept"))
        #expect(!first.text.contains("wrong-pass-word-xxxx"))
        _ = try await harness.signIn(password: "wrong-pass-word-xxxx")
        _ = try await harness.signIn(password: "wrong-pass-word-xxxx")
        let blocked = try await harness.signIn().login
        #expect(blocked.status == 429)
        #expect((Int(blocked.header("Retry-After") ?? "") ?? 0) > 0)
    }

    @Test func checksNoMorePasswordsAtOnceThanTheFailureLimitAllows() async throws {
        let harness = try Harness()
        let client = try await harness.clientID()
        let request = try Harness.hiddenRequest(try await harness.authorize(client))
        harness.icloud.close()
        let statuses = await withTaskGroup(of: Int.self) { group in
            for guess in 0..<8 {
                group.addTask {
                    (try? await harness.login(request, password: "guess-\(guess)").status) ?? 0
                }
            }
            // Three are waiting on iCloud; the other five were turned away at once.
            var done: [Int] = []
            for await status in group {
                done.append(status)
                if done.count == 5 {
                    #expect(done.allSatisfy { $0 == 429 })
                    #expect(harness.icloud.calls == 3)
                    harness.icloud.open()
                }
            }
            return done
        }
        #expect(statuses.filter { $0 == 401 }.count == 3)
        #expect(statuses.filter { $0 == 429 }.count == 5)
        #expect(harness.icloud.calls == 3)
    }

    @Test func capsSignInAttemptsPerAppleIDAcrossIPs() async throws {
        let harness = try Harness()
        let client = try await harness.clientID()
        let request = try Harness.hiddenRequest(try await harness.authorize(client))
        func attempt(_ ip: Int, _ appleID: String = FakeICloud.appleID) async throws -> OAuthResponse {
            try await harness.login(request, appleID: appleID, password: "wrong", ip: "203.0.113.\(ip)")
        }
        for ip in 0..<10 { #expect(try await attempt(ip).status == 401) }
        let blocked = try await attempt(10, FakeICloud.appleID.uppercased())
        #expect(blocked.status == 429)
        #expect((Int(blocked.header("Retry-After") ?? "") ?? 0) > 0)
        #expect(harness.icloud.calls == 10)
        #expect(try await attempt(11, "other@icloud.com").status == 401)
    }

    // Quotes and backslashes are the worst case: JSON and the URL both escape them.
    @Test(arguments: [
        String(repeating: "s", count: 4096), String(repeating: "\"\\", count: 1000), "ünï 🎉 +&=#",
    ])
    func returnsAStateUnchanged(_ state: String) async throws {
        let harness = try Harness()
        let client = try await harness.clientID()
        let page = try await harness.authorize(client, ["state": state])
        #expect(page.status == 200)
        let login = try await harness.login(try Harness.hiddenRequest(page))
        #expect(login.status == 303)
        #expect(try Harness.locationParameter(login, "state") == state)
    }

    @Test func refusesAStateTooLongToReturnInsteadOfCuttingIt() async throws {
        let harness = try Harness()
        let client = try await harness.clientID()
        let response = try await harness.authorize(client, ["state": String(repeating: "s", count: 4097)])
        #expect(response.status == 302)
        #expect(try Harness.locationParameter(response, "error") == "invalid_request")
        #expect(try Harness.locationParameter(response, "state").count == 4097)
    }

    @Test(arguments: [
        ("http://127.0.0.1:3118/callback", "http://127.0.0.1:3118"),
        ("http://localhost:3118/callback", "http://localhost:3118"),
        // CSP has no way to name an IPv6 address.
        ("http://[::1]:3118/callback", "http:"),
    ])
    func letsTheSignInFormRedirectToEveryKindOfLoopbackAddress(_ redirect: String, _ source: String)
        async throws
    {
        let harness = try Harness()
        let client = try await harness.clientID([redirect])
        let page = try await harness.authorize(client, ["redirect_uri": redirect])
        #expect(page.status == 200)
        #expect(page.header("Content-Security-Policy")?.contains("form-action 'self' \(source);") == true)
    }

    @Test func enforcesAllowedAppleIDsBeforeAskingICloud() async throws {
        let harness = try Harness(allowedAppleIDs: ["Someone@icloud.com"])
        let login = try await harness.signIn().login
        #expect(login.status == 403)
        #expect(harness.icloud.calls == 0)
        #expect(try await harness.signIn(appleID: "SOMEONE@icloud.com", password: "x").login.status == 401)
    }

    @Test func saysSoWhenICloudCannotBeReached() async throws {
        let harness = try Harness()
        harness.icloud.answer = .unreachable
        let login = try await harness.signIn().login
        #expect(login.status == 502)
        #expect(login.text.contains("Couldn&#39;t reach iCloud"))
    }

    @Test func refusesAForgedOrExpiredSignInRequest() async throws {
        let harness = try Harness()
        #expect(try await harness.login("abc").status == 400)

        let client = try await harness.clientID()
        let page = try await harness.authorize(client)
        harness.clock.advance(16 * 60)
        let late = try await harness.login(try Harness.hiddenRequest(page))
        #expect(late.status == 400)
        #expect(late.text.contains("expired"))
    }

    @Test func refusesAResourceOtherThanThisMCPServer() async throws {
        let harness = try Harness()
        let client = try await harness.clientID()
        let response = try await harness.authorize(client, ["resource": "https://other.example/mcp"])
        #expect(response.status == 302)
        #expect(try Harness.locationParameter(response, "error") == "invalid_target")
        #expect(try Harness.locationParameter(response, "iss") == "\(Harness.base)/")
    }

    @Test(arguments: [Harness.base, "\(Harness.base)/", "\(Harness.resource)/"])
    func acceptsTheBareOriginAsTheResourceAsSomeClientsSend(_ resource: String) async throws {
        let harness = try Harness()
        let client = try await harness.clientID()
        #expect(try await harness.authorize(client, ["resource": resource]).status == 200)
    }
}

@Suite struct OAuthTokens {
    @Test func exchangesTheCodeForTokensThatCarryTheCredentials() async throws {
        let harness = try Harness()
        let response = try await harness.tokens().response
        #expect(response.status == 200)
        #expect(response.header("Cache-Control") == "no-store")
        #expect(try Harness.json(response, "token_type") == "Bearer")
        #expect(try Harness.jsonNumber(response, "expires_in") == 3600)
        #expect(!response.text.contains(FakeICloud.password))

        let credentials = try #require(
            harness.server.credentials(forAccessToken: try Harness.json(response, "access_token")))
        #expect(credentials.appleID == FakeICloud.appleID)
        #expect(credentials.appPassword == FakeICloud.password)
    }

    @Test func takesTheClientIDFromABasicHeader() async throws {
        let harness = try Harness()
        let signedIn = try await harness.signIn()
        let basic = Data("\(signedIn.client):unused".utf8).base64EncodedString()
        let response = try await harness.token(
            [
                ("grant_type", "authorization_code"),
                ("code", try Harness.locationParameter(signedIn.login, "code")),
                ("code_verifier", Harness.verifier),
            ],
            headers: [(name: "Authorization", value: "Basic \(basic)")]
        )
        #expect(response.status == 200)
        #expect(try Harness.json(response, "token_type") == "Bearer")
    }

    @Test func rejectsAWrongPKCEVerifier() async throws {
        let harness = try Harness()
        let signedIn = try await harness.signIn()
        let response = try await harness.token([
            ("grant_type", "authorization_code"), ("client_id", signedIn.client),
            ("code", try Harness.locationParameter(signedIn.login, "code")),
            ("code_verifier", String(repeating: "w", count: 43)),
        ])
        #expect(response.status == 400)
        #expect(try Harness.json(response, "error") == "invalid_grant")
    }

    @Test func redeemsACodeOnceForTheClientItWasIssuedToWithinAMinute() async throws {
        let harness = try Harness()
        let signedIn = try await harness.signIn()
        let code = try Harness.locationParameter(signedIn.login, "code")
        func exchange(_ client: String, _ code: String) async throws -> OAuthResponse {
            try await harness.token([
                ("grant_type", "authorization_code"), ("client_id", client), ("code", code),
                ("code_verifier", Harness.verifier),
            ])
        }

        let other = try Harness.json(try await harness.register([Harness.claude], name: "Other"), "client_id")
        #expect(try Harness.json(try await exchange(other, code), "error") == "invalid_grant")
        #expect(try await exchange(signedIn.client, code).status == 200)
        #expect(try Harness.json(try await exchange(signedIn.client, code), "error") == "invalid_grant")

        let second = try await harness.signIn()
        harness.clock.advance(61)
        let late = try await exchange(second.client, try Harness.locationParameter(second.login, "code"))
        #expect(try Harness.json(late, "error") == "invalid_grant")
    }

    @Test func rotatesRefreshTokensAndRefusesASpentOne() async throws {
        let harness = try Harness()
        let issued = try await harness.tokens()
        let first = try Harness.json(issued.response, "refresh_token")

        let rotated = try await harness.refresh(issued.client, first)
        #expect(rotated.status == 200)
        let second = try Harness.json(rotated, "refresh_token")
        #expect(second != first)
        #expect(harness.icloud.calls == 2)  // sign-in + refresh re-check
        #expect(harness.server.credentials(forAccessToken: try Harness.json(rotated, "access_token")) != nil)

        let replay = try await harness.refresh(issued.client, first)
        #expect(replay.status == 400)
        #expect(try Harness.json(replay, "error") == "invalid_grant")
        #expect(try await harness.refresh(issued.client, second).status == 200)
    }

    @Test func endsTheSignInWhenICloudNoLongerAcceptsThePassword() async throws {
        let harness = try Harness()
        let issued = try await harness.tokens()
        harness.icloud.answer = .rejected
        let refreshed = try await harness.refresh(
            issued.client, try Harness.json(issued.response, "refresh_token"))
        #expect(refreshed.status == 400)
        #expect(try Harness.json(refreshed, "error") == "invalid_grant")
    }

    @Test func aRefreshThatCannotReachICloudLeavesTheTokenUsable() async throws {
        let harness = try Harness()
        let issued = try await harness.tokens()
        let token = try Harness.json(issued.response, "refresh_token")
        harness.icloud.answer = .unreachable
        #expect(try await harness.refresh(issued.client, token).status == 500)
        harness.icloud.answer = .ok
        #expect(try await harness.refresh(issued.client, token).status == 200)
    }

    @Test func capsTheSignInAtTheRefreshTokenLifetime() async throws {
        let harness = try Harness(refreshTokenLifetimeSeconds: 7200)
        let issued = try await harness.tokens()
        let token = try Harness.json(issued.response, "refresh_token")

        // A rotated token keeps the first one's expiry, and the access token never outlives it.
        harness.clock.advance(5400)
        let rotated = try await harness.refresh(issued.client, token)
        #expect(try Harness.jsonNumber(rotated, "expires_in") == 1800)
        harness.clock.advance(1801)
        let late = try await harness.refresh(issued.client, try Harness.json(rotated, "refresh_token"))
        #expect(try Harness.json(late, "error") == "invalid_grant")
        #expect(harness.server.credentials(forAccessToken: try Harness.json(rotated, "access_token")) == nil)
    }

    @Test func refusesAnExpiredOrForeignAccessToken() async throws {
        let harness = try Harness()
        let response = try await harness.tokens().response
        let access = try Harness.json(response, "access_token")
        harness.clock.advance(3601)
        #expect(harness.server.credentials(forAccessToken: access) == nil)
        harness.clock.advance(-3601)
        #expect(harness.server.credentials(forAccessToken: access) != nil)

        // A refresh token, or a token sealed with another key, is not an access token.
        #expect(
            harness.server.credentials(forAccessToken: try Harness.json(response, "refresh_token")) == nil)
        let otherKey = try Harness(key: Data(repeating: 7, count: 32))
        #expect(otherKey.server.credentials(forAccessToken: access) == nil)
        #expect(harness.server.credentials(forAccessToken: "") == nil)
    }

    @Test func tellsWhichOAuthClientIsCallingByFingerprintAndNameOnly() async throws {
        let harness = try Harness()
        let issued = try await harness.tokens()
        let seen = try #require(
            harness.server.client(forAccessToken: try Harness.json(issued.response, "access_token")))
        #expect(seen.name == "Claude")
        #expect(seen.id.count == 22)
        #expect(seen.id == TokenHash.fingerprint(issued.client))
        #expect(!issued.client.contains(seen.id))
        #expect(harness.server.client(forAccessToken: "forged") == nil)
    }

    @Test func neverLogsThePasswordAppleIDCodesOrTokens() async throws {
        let harness = try Harness()
        let issued = try await harness.tokens()
        _ = try await harness.signIn(password: "wrong-pass-word-xxxx")
        harness.icloud.answer = .unreachable
        _ = try await harness.signIn()
        _ = try await harness.refresh(issued.client, try Harness.json(issued.response, "refresh_token"))

        let log = harness.logs.text
        #expect(harness.logs.all.count >= 4)
        let secrets = [
            FakeICloud.password, FakeICloud.appleID, issued.code, issued.client,
            try Harness.json(issued.response, "access_token"),
            try Harness.json(issued.response, "refresh_token"),
            Harness.key.base64EncodedString(), "wrong-pass-word-xxxx",
        ]
        for secret in secrets { #expect(!log.contains(secret)) }
    }

    @Test func neverPrintsItsKeyOrCredentials() throws {
        let harness = try Harness()
        var dumped = ""
        dump(harness.server, to: &dumped)
        dump(try OAuthConfiguration(publicURL: Harness.base, tokenKey: Harness.key), to: &dumped)
        #expect(!dumped.contains("32 bytes"))
        #expect(!dumped.contains(Harness.key.base64EncodedString()))
        #expect(!dumped.contains("tokenKey"))
    }
}

/// A sign-in the TypeScript server began, finished here: the tokens in `test/fixtures/tokens`
/// are one client, its pending sign-in, its code and its tokens, sealed by the TypeScript code.
/// This is what happens to people who are signed in, or half way through, at cutover.
@Suite struct TokensFromTheTypeScriptServer {
    struct Stored: Decodable {
        struct Token: Decodable {
            var name: String
            var token: String
        }
        var key: String
        var opens: [Token]

        func token(_ name: String) throws -> String {
            guard let found = opens.first(where: { $0.name == name }) else {
                throw Harness.Missing(description: name)
            }
            return found.token
        }
    }

    /// RFC 7636's example verifier, whose challenge the stored sign-in carries.
    static let verifier = "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk"

    let stored: Stored
    let harness: Harness

    init() throws {
        let file = RepoPaths.fixtures.appending(path: "tokens/sealed.json")
        stored = try JSONDecoder().decode(Stored.self, from: Data(contentsOf: file))
        harness = try Harness(key: try #require(Data(base64Encoded: stored.key)))
        // Ten seconds after the stored sign-in began.
        harness.clock.advance(1_798_372_810 - harness.clock.now.timeIntervalSince1970)
    }

    @Test func aStoredAccessTokenStillCarriesTheCredentials() throws {
        for name in ["an access token", "an access token from before clients had names"] {
            let token = try stored.token(name)
            let credentials = try #require(harness.server.credentials(forAccessToken: token))
            #expect(credentials.appleID == "me@icloud.com")
            #expect(credentials.appPassword == "abcd-efgh-ijkl-mnop")
            #expect(harness.server.client(forAccessToken: token)?.id == "SDR5TD1Hqh-Mlnf8EvNT3t")
        }
        #expect(harness.server.client(forAccessToken: try stored.token("an access token"))?.name == "Claude")
        let expired = try stored.token("an expired access token, which still opens")
        #expect(harness.server.credentials(forAccessToken: expired) == nil)
        #expect(harness.server.client(forAccessToken: expired)?.name == "Claude")
    }

    @Test func aStoredClientCanStartASignIn() async throws {
        let page = try await harness.authorize(try stored.token("a registered client"))
        #expect(page.status == 200)
        let unnamed = try await harness.authorize(try stored.token("a client with no name"))
        #expect(unnamed.status == 200)
    }

    @Test func aPageOpenedBeforeTheSwitchSignsIn() async throws {
        let login = try await harness.login(try stored.token("a pending sign-in"))
        #expect(login.status == 303)
        #expect(try Harness.locationParameter(login, "state") == "state with \"quotes\", / and ünïcode 🎉")

        let code = try Harness.locationParameter(login, "code")
        let response = try await harness.token([
            ("grant_type", "authorization_code"), ("client_id", try stored.token("a registered client")),
            ("code", code), ("code_verifier", Self.verifier),
        ])
        #expect(response.status == 200)
    }

    @Test func aStoredCodeIsExchangedOnce() async throws {
        let form = [
            ("grant_type", "authorization_code"), ("client_id", try stored.token("a registered client")),
            ("code", try stored.token("an authorization code")), ("code_verifier", Self.verifier),
            ("redirect_uri", Harness.claude),
        ]
        let response = try await harness.token(form)
        #expect(response.status == 200)
        #expect(harness.server.credentials(forAccessToken: try Harness.json(response, "access_token")) != nil)
        #expect(try Harness.json(try await harness.token(form), "error") == "invalid_grant")
    }

    @Test func aStoredRefreshTokenRefreshes() async throws {
        let client = try stored.token("a registered client")
        let response = try await harness.refresh(client, try stored.token("a refresh token"))
        #expect(response.status == 200)
        let access = try Harness.json(response, "access_token")
        #expect(harness.server.credentials(forAccessToken: access)?.appleID == "me@icloud.com")
        #expect(harness.server.client(forAccessToken: access)?.name == "Claude")
        // By another client it is refused.
        let other = try await harness.refresh(
            try stored.token("a client with no name"), try stored.token("a refresh token"))
        #expect(try Harness.json(other, "error") == "invalid_grant")
    }
}

@Suite struct OAuthConfigurationTests {
    @Test func takesAnOriginAndA32ByteKey() throws {
        let configuration = try OAuthConfiguration(
            publicURL: "HTTPS://MCP.Example.com:443/",
            tokenKey: Harness.key,
            extraRedirectURIs: ["https://app.example.com/cb"],
            allowedAppleIDs: ["Me@iCloud.com"]
        )
        #expect(configuration.publicOrigin == "https://mcp.example.com")
        #expect(
            configuration.redirectURIs == [
                OAuthConfiguration.claudeRedirectURI, "https://app.example.com/cb",
            ])
        #expect(configuration.allowedAppleIDs == ["me@icloud.com"])
        #expect(configuration.accessTokenLifetimeSeconds == 3600)
        #expect(configuration.refreshTokenLifetimeSeconds == 30 * 86_400)
        #expect(
            try OAuthConfiguration(publicURL: "http://localhost:3000", tokenKey: Harness.key).publicOrigin
                == "http://localhost:3000")
    }

    @Test func refusesWhatTheTypeScriptConfigurationRefuses() {
        func invalid(_ url: String, key: Data = Harness.key, extra: [String] = []) -> OAuthConfiguration
            .Invalid?
        {
            do {
                _ = try OAuthConfiguration(publicURL: url, tokenKey: key, extraRedirectURIs: extra)
                return nil
            } catch {
                return error
            }
        }
        #expect(invalid("http://mcp.example.com") == .publicURLNotHTTPS)
        #expect(invalid("https://mcp.example.com/path") == .publicURLNotAnOrigin)
        #expect(invalid("https://mcp.example.com/?x=1") == .publicURLNotAnOrigin)
        #expect(invalid("mcp.example.com") == .publicURLNotAnOrigin)
        #expect(invalid("https://mcp.example.com", key: Data(count: 16)) == .tokenKeyNot32Bytes)
        #expect(
            invalid("https://mcp.example.com", extra: ["http://app.example.com/cb"]) == .redirectURINotHTTPS)
        #expect(invalid("https://mcp.example.com", extra: ["nope"]) == .redirectURINotHTTPS)
        #expect("\(OAuthConfiguration.Invalid.tokenKeyNot32Bytes)".contains("openssl rand -base64 32"))
    }
}

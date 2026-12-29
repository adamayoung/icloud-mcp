import DAVKit
import DAVTestSupport
import Foundation
import ICloudCore
import NIOCore
import NIOHTTP1
import NIOPosix
import Testing

/// The real transport against a small HTTP server on the loopback address.
@Suite struct HTTPClientTransportTests {
    @Test func sendsTheRequestAsGivenAndNeverFollowsARedirect() async throws {
        let server = try await LocalServer.start()
        let transport = HTTPClientTransport()
        do {
            let request = DAVRequest(
                method: "PROPFIND",
                url: try server.url("/redirect"),
                headers: ["Depth": "1", "Authorization": "Basic abc"],
                body: Data("<propfind/>".utf8)
            )
            let response = try await transport.send(request, timeout: .seconds(5))
            #expect(response.status == 302)
            #expect(response.headers["location"] == "/echo")
            #expect(server.paths == ["/redirect"])

            let echo = try await transport.send(
                DAVRequest(
                    method: "REPORT", url: try server.url("/echo"), headers: ["Depth": "1"],
                    body: Data("hi".utf8)),
                timeout: .seconds(5))
            #expect(echo.status == 207)
            #expect(echo.headers["etag"] == "\"e1\"")
            #expect(String(decoding: echo.body, as: UTF8.self) == "REPORT /echo depth=1 body=hi")
        } catch {
            try? await transport.shutdown()
            try? await server.stop()
            throw error
        }
        try await transport.shutdown()
        try await server.stop()
    }

    @Test func stopsAtTheBodyLimitAndSkipsABodyItWasToldNotToRead() async throws {
        let server = try await LocalServer.start()
        let transport = HTTPClientTransport()
        var tooLarge: DAVTransportError?
        var chunked: DAVTransportError?
        var unread: DAVResponse?
        do {
            _ = try await transport.send(
                DAVRequest(method: "GET", url: try server.url("/big"), bodyLimit: 100), timeout: .seconds(5))
        } catch { tooLarge = error as? DAVTransportError }
        do {
            _ = try await transport.send(
                DAVRequest(method: "GET", url: try server.url("/chunked"), bodyLimit: 100),
                timeout: .seconds(5))
        } catch { chunked = error as? DAVTransportError }
        unread = try? await transport.send(
            DAVRequest(method: "PUT", url: try server.url("/big"), readsBody: false), timeout: .seconds(5))
        try await transport.shutdown()
        try await server.stop()

        #expect(tooLarge == .bodyTooLarge(declared: 5000))
        #expect(chunked == .bodyTooLarge(declared: nil))
        #expect(unread?.status == 200)
        #expect(unread?.body.isEmpty == true)
    }

    @Test func reportsATimeoutAndAFailureWithoutDetail() async throws {
        let server = try await LocalServer.start()
        let transport = HTTPClientTransport()
        var slow: DAVTransportError?
        var closed: DAVTransportError?
        do {
            _ = try await transport.send(
                DAVRequest(method: "GET", url: try server.url("/slow")), timeout: .milliseconds(200))
        } catch { slow = error as? DAVTransportError }
        let port = server.port
        try await server.stop()
        do {
            let url = try #require(URL(string: "http://127.0.0.1:\(port)/echo"))
            _ = try await transport.send(DAVRequest(method: "GET", url: url), timeout: .seconds(5))
        } catch { closed = error as? DAVTransportError }
        try await transport.shutdown()

        #expect(slow == .timedOut)
        #expect(closed == .failed)
    }

    /// The client and the real transport together, with the test-only host rule.
    @Test func theClientFollowsARedirectItsRuleAllowsAndRefusesAnother() async throws {
        let server = try await LocalServer.start()
        let other = try await LocalServer.start()
        let transport = HTTPClientTransport()
        let client = DAVClient(
            service: .calendar,
            credentials: try FakeICloud.credentials(),
            endpoints: .testing(dav: try server.url("/redirect")),
            transport: transport
        )
        var followed: DAVMultistatus?
        var refused: ICloudError?
        do {
            followed = try await client.propfind(try server.url("/redirect"), depth: .resource, body: "<x/>")
            _ = try await client.propfind(
                try server.url("/away?to=\(other.port)"), depth: .resource, body: "<x/>")
        } catch { refused = error as? ICloudError }
        try await transport.shutdown()
        try await server.stop()
        try await other.stop()

        #expect(followed?.url.path == "/echo")
        #expect(refused == .refused("Refusing to send credentials to a host that is not iCloud"))
        #expect(other.paths.isEmpty)
        #expect(
            server.authorizations == [
                FakeICloud.authorization, FakeICloud.authorization, FakeICloud.authorization,
            ])
    }
}

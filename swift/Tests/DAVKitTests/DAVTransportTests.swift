import DAVKit
import Foundation
import Testing

/// The seam a fake iCloud plugs into.
struct FakeTransport: DAVTransport {
    func send(_ request: DAVRequest, timeout: Duration) async throws -> DAVResponse {
        DAVResponse(status: request.method == "PROPFIND" ? 207 : 405, headers: ["etag": "\"1\""])
    }
}

@Test func aTransportAnswersPlainRequests() async throws {
    let url = try #require(URL(string: "https://caldav.icloud.com/"))
    let transport: any DAVTransport = FakeTransport()
    let response = try await transport.send(DAVRequest(method: "PROPFIND", url: url), timeout: .seconds(1))
    #expect(response.status == 207)
    #expect(response.body.isEmpty)
    #expect(DAVPrecondition.etag("\"1\"") != .create)
    #expect(DAVResource(url: url, etag: nil, data: "BEGIN:VCARD").etag == nil)
}

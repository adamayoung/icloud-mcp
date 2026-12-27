import ICloudCore
import ICloudMail
import OAuthServer
import Testing

@testable import App

@Suite struct MailLoginCheckTests {
    private let credentials = try? AppleCredentials(appleID: "me@icloud.com", appPassword: "password")

    @Test func aLoginThatWorksIsAccepted() async throws {
        #expect(try await check(failingWith: nil) == .ok)
    }

    @Test func onlyARejectedLoginIsAWrongPassword() async throws {
        #expect(try await check(failingWith: .authenticationRejected) == .rejected)
        // Not reaching iCloud says nothing about the password, so it must not count as a failure.
        await #expect(throws: ICloudError.self) {
            try await check(failingWith: .unavailable(.init(code: "TIMEOUT")))
        }
    }

    private func check(failingWith error: ICloudError?) async throws -> CredentialVerdict {
        try await MailLoginCheck(mail: FakeMail(error: error)).verify(try #require(credentials))
    }
}

/// Only logs in.
private struct FakeMail: MailConnecting {
    struct Unused: Error {}
    let error: ICloudError?

    func verifyLogin(_ credentials: AppleCredentials) async throws {
        if let error { throw error }
    }

    func withReadSession<Result: Sendable>(
        _ credentials: AppleCredentials, _ work: @Sendable (any MailReadSession) async throws -> Result
    ) async throws -> Result { throw Unused() }

    func withWriteSession<Result: Sendable>(
        _ credentials: AppleCredentials, _ work: @Sendable (any MailWriteSession) async throws -> Result
    ) async throws -> Result { throw Unused() }

    func searchAllFolders(
        _ search: AllFoldersSearch, credentials: AppleCredentials
    ) async throws -> AllFoldersSearchResult { throw Unused() }

    func diagnose(_ credentials: AppleCredentials) async -> MailDiagnosis {
        MailDiagnosis(ok: false, host: "", port: 0, authenticated: false, steps: [])
    }
}

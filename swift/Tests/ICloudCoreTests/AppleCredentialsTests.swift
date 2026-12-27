import ICloudCore
import Testing

@Suite struct AppleCredentialsTests {
    let credentials = try? AppleCredentials(appleID: "you@icloud.com", appPassword: "abcd-efgh-ijkl-mnop")

    @Test func keepsWhatItWasGiven() throws {
        let credentials = try #require(credentials)
        #expect(credentials.appleID == "you@icloud.com")
        #expect(credentials.appPassword == "abcd-efgh-ijkl-mnop")
    }

    @Test func refusesEmptyValues() {
        #expect(throws: AppleCredentials.Invalid.emptyAppleID) {
            try AppleCredentials(appleID: "", appPassword: "x")
        }
        #expect(throws: AppleCredentials.Invalid.emptyAppPassword) {
            try AppleCredentials(appleID: "you@icloud.com", appPassword: "")
        }
    }

    @Test func neverShowsItsValuesAsText() throws {
        let credentials = try #require(credentials)
        var dumped = ""
        dump(credentials, to: &dumped)
        let texts = [
            "\(credentials)", String(describing: credentials), String(reflecting: credentials), dumped,
            "\([credentials])", "\(Optional(credentials) as Any)", "\(["key": credentials])",
        ]
        for text in texts {
            #expect(!text.contains("you@icloud.com"), "\(text)")
            #expect(!text.contains("abcd-efgh"), "\(text)")
        }
        #expect("\(credentials)" == "AppleCredentials([REDACTED])")
    }
}

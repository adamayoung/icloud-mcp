import Foundation
import ServerSupport
import TestSupport
import Testing

/// Tokens made by the TypeScript server still work here. If one of these fails, people would be
/// signed out by the switch: don't mint new vectors to make it pass.
enum TokenVectors {
    struct Sealed: Decodable {
        struct Opens: Decodable, CustomTestStringConvertible {
            var name: String
            var kind: String
            var token: String
            var testDescription: String { name }
        }
        var key: String
        var opens: [Opens]
        var refused: [Opens]
    }

    struct Confirm: Decodable {
        struct Check: Decodable, CustomTestStringConvertible {
            struct Claim: Decodable {
                var binding: String
                var jti: String
                var expiresAtMs: Double
            }
            enum Result: Decodable {
                case claim(Claim)
                case refusal(String)

                init(from decoder: any Decoder) throws {
                    let value = try decoder.singleValueContainer()
                    if let refusal = try? value.decode(String.self) {
                        self = .refusal(refusal)
                    } else {
                        self = .claim(try value.decode(Claim.self))
                    }
                }
            }
            var name: String
            var appleId: String
            var tool: String
            var at: Double
            var token: String
            var result: Result
            var testDescription: String { name }
        }
        var key: String
        var checks: [Check]
    }

    struct Hashes: Decodable {
        struct Fingerprint: Decodable {
            var value: String
            var hash: String
        }
        var fingerprint: [Fingerprint]
    }

    static func data(_ name: String) throws -> Data {
        try Data(contentsOf: RepoPaths.fixtures.appending(path: "tokens/\(name).json"))
    }

    static func load<T: Decodable>(_ name: String, as type: T.Type) throws -> T {
        try JSONDecoder().decode(type, from: data(name))
    }

    /// The payloads of `sealed.json` by vector name, as parsed JSON, for comparing whole objects.
    static func payloads() throws -> [String: NSObject] {
        let root = try JSONSerialization.jsonObject(with: data("sealed")) as? [String: Any]
        var out: [String: NSObject] = [:]
        for case let entry as [String: Any] in root?["opens"] as? [Any] ?? [] {
            if let name = entry["name"] as? String, let payload = entry["payload"] as? NSObject {
                out[name] = payload
            }
        }
        return out
    }

    static let sealed = Result { try load("sealed", as: Sealed.self) }
    static let confirm = Result { try load("confirm", as: Confirm.self) }
}

@Suite struct StoredOAuthTokens {
    let sealer: TokenSealer
    let payloads: [String: NSObject]

    init() throws {
        let key = try #require(Data(base64Encoded: TokenVectors.sealed.get().key))
        sealer = try TokenSealer(key: key)
        payloads = try TokenVectors.payloads()
    }

    @Test func thereAreVectors() throws {
        #expect(try TokenVectors.sealed.get().opens.count >= 8)
        #expect(try TokenVectors.sealed.get().refused.count >= 11)
    }

    @Test(arguments: (try? TokenVectors.sealed.get().opens) ?? [])
    func opens(_ vector: TokenVectors.Sealed.Opens) throws {
        let kind = try #require(TokenKind(rawValue: vector.kind))
        let json = try #require(sealer.open(kind, vector.token))
        let opened = try #require(try JSONSerialization.jsonObject(with: json) as? NSObject)
        #expect(opened == payloads[vector.name])
    }

    @Test(arguments: (try? TokenVectors.sealed.get().refused) ?? [])
    func refuses(_ vector: TokenVectors.Sealed.Opens) throws {
        let kind = try #require(TokenKind(rawValue: vector.kind))
        #expect(sealer.open(kind, vector.token) == nil)
    }

    @Test func opensWhatItSeals() throws {
        struct Payload: Codable, Equatable {
            var cid: String
            var n: String?
            var exp: Int
        }
        let payload = Payload(cid: "abc", n: nil, exp: 1_798_372_800)
        let token = try sealer.seal(.access, payload)
        #expect(token.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") })
        #expect(sealer.open(.access, token, as: Payload.self) == payload)
        #expect(sealer.open(.refresh, token) == nil)
        // A missing name is left out, not written as null: the TypeScript server refuses null.
        let json = try #require(sealer.open(.access, token))
        #expect(!String(decoding: json, as: UTF8.self).contains("null"))
        // Two seals of one payload differ, because each has its own IV.
        #expect(try sealer.seal(.access, payload) != token)
    }

    @Test func refusesAKeyOfTheWrongLength() {
        #expect(throws: TokenSealer.KeyError.wrongLength) { try TokenSealer(key: Data(count: 31)) }
    }

    @Test func neverPrintsItsKey() throws {
        #expect("\(sealer)" == "[TokenSealer]")
        #expect(String(reflecting: sealer) == "[TokenSealer]")
        var dumped = ""
        dump(sealer, to: &dumped)
        #expect(!dumped.contains("key"))
    }
}

@Suite struct StoredConfirmTokens {
    @Test(arguments: (try? TokenVectors.confirm.get().checks) ?? [])
    func checks(_ vector: TokenVectors.Confirm.Check) throws {
        let key = try #require(Data(base64Encoded: TokenVectors.confirm.get().key))
        let at = Date(timeIntervalSince1970: vector.at / 1000)
        let confirmations = try WriteConfirmer(rootKey: key, now: { at }).forAccount(vector.appleId)
        switch vector.result {
        case .claim(let expected):
            let claim = try confirmations.check(tool: vector.tool, token: vector.token)
            #expect(claim.binding == expected.binding)
            #expect(claim.id == expected.jti)
            #expect(claim.expiresAt == Date(timeIntervalSince1970: expected.expiresAtMs / 1000))
        case .refusal(let reason):
            let expected: ConfirmRefusal = reason == "expired" ? .expired : .invalid
            #expect(throws: expected) { try confirmations.check(tool: vector.tool, token: vector.token) }
        }
    }

    @Test func thereAreVectors() throws {
        #expect(try TokenVectors.confirm.get().checks.count >= 7)
    }
}

@Suite struct WriteConfirmerTests {
    final class Clock: @unchecked Sendable {
        var now = Date(timeIntervalSince1970: 1_798_372_800)
    }

    @Test func issuesATokenThatCommitsOnce() throws {
        let clock = Clock()
        let confirmer = try WriteConfirmer(rootKey: Data(0..<32), now: { clock.now })
        let mine = confirmer.forAccount("me@icloud.com")
        let issued = try mine.issue(tool: "mail_mark_read", binding: "hash")
        #expect(issued.expiresAt == clock.now.addingTimeInterval(600))

        let claim = try mine.check(tool: "mail_mark_read", token: issued.confirmToken)
        #expect(claim.binding == "hash")
        #expect(claim.expiresAt == issued.expiresAt)
        #expect(mine.consume(claim))
        #expect(!mine.consume(claim))

        #expect(throws: ConfirmRefusal.invalid) {
            try mine.check(tool: "mail_flag_message", token: issued.confirmToken)
        }
        #expect(throws: ConfirmRefusal.invalid) {
            try confirmer.forAccount("you@icloud.com").check(
                tool: "mail_mark_read", token: issued.confirmToken)
        }
        clock.now.addTimeInterval(600)
        #expect(throws: ConfirmRefusal.expired) {
            try mine.check(tool: "mail_mark_read", token: issued.confirmToken)
        }
    }

    @Test func aKeyPerProcessWhenThereIsNoRootKey() throws {
        let first = try WriteConfirmer().forAccount("me@icloud.com")
        let second = try WriteConfirmer().forAccount("me@icloud.com")
        let issued = try first.issue(tool: "t", binding: "b")
        #expect(try first.check(tool: "t", token: issued.confirmToken).binding == "b")
        #expect(throws: ConfirmRefusal.invalid) { try second.check(tool: "t", token: issued.confirmToken) }
    }

    @Test func aConfirmTokenIsNotAnOAuthToken() throws {
        let root = Data(0..<32)
        let issued = try WriteConfirmer(rootKey: root).forAccount("me@icloud.com").issue(
            tool: "t", binding: "b")
        #expect(try TokenSealer(key: root).open(.confirm, issued.confirmToken) == nil)
    }
}

@Suite struct TokenHashTests {
    @Test func fingerprintsMatchTheStoredOnes() throws {
        let vectors = try TokenVectors.load("hashes", as: TokenVectors.Hashes.self).fingerprint
        #expect(vectors.count >= 5)
        for vector in vectors {
            #expect(TokenHash.fingerprint(vector.value) == vector.hash, "\(vector.value)")
        }
    }

    @Test func randomIDsAre16BytesAndDiffer() {
        let ids = Set((0..<100).map { _ in TokenHash.randomID() })
        #expect(ids.count == 100)
        #expect(ids.allSatisfy { $0.utf8.count == 22 })
    }
}

@Suite struct Base64URLTests {
    @Test func readsWhatNodeReads() {
        #expect(Base64URL.decode("AQID") == Data([1, 2, 3]))
        #expect(Base64URL.decode("AQI") == Data([1, 2]))
        #expect(Base64URL.decode("AQ") == Data([1]))
        // Spare bits and a single left-over character are ignored, as Node does.
        #expect(Base64URL.decode("AR") == Data([1]))
        #expect(Base64URL.decode("AQIDA") == Data([1, 2, 3]))
        #expect(Base64URL.decode("") == Data())
        #expect(Base64URL.decode("AQ==") == nil)
        #expect(Base64URL.decode("A+/D") == nil)
        #expect(Base64URL.decode("AQ D") == nil)
    }

    @Test func writesTheURLAlphabetWithoutPadding() {
        #expect(Base64URL.encode([0xfb, 0xff]) == "-_8")
        #expect(Base64URL.encode([UInt8]()) == "")
    }
}

@Suite struct UsedTokensTests {
    @Test func anIDIsUsedOnceUntilItExpires() {
        let clock = WriteConfirmerTests.Clock()
        let used = UsedTokens(now: { clock.now })
        let expiry = clock.now.addingTimeInterval(60)
        #expect(used.consume("a", expiresAt: expiry))
        #expect(!used.consume("a", expiresAt: expiry))
        #expect(used.consume("b", expiresAt: expiry))
        clock.now.addTimeInterval(60)
        #expect(used.consume("a", expiresAt: clock.now.addingTimeInterval(60)))
    }

    @Test func staysBounded() {
        let clock = WriteConfirmerTests.Clock()
        let used = UsedTokens(maxEntries: 3, now: { clock.now })
        let later = clock.now.addingTimeInterval(60)
        #expect(used.consume("expired", expiresAt: clock.now.addingTimeInterval(1)))
        #expect(used.consume("a", expiresAt: later))
        #expect(used.consume("b", expiresAt: later))
        clock.now.addTimeInterval(2)
        // Full: the expired id goes first, then the oldest.
        #expect(used.consume("c", expiresAt: later))
        #expect(!used.consume("a", expiresAt: later))
        #expect(used.consume("d", expiresAt: later))
        #expect(used.consume("a", expiresAt: later))
    }
}

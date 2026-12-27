import Foundation
import OAuthServer
import TestSupport
import Testing

/// Sends the Swift endpoints the requests in `Tests/Fixtures/OAuthServer/exchanges.jsonl` and
/// holds every status, header and body to what the TypeScript server answered. Claude, ChatGPT
/// and Meta Muse all signed in against those answers, so a difference here is a risk at cutover.
///
/// `npx tsx swift/Tests/Fixtures/OAuthServer/generate.mjs` rewrites the file from the
/// TypeScript server. Don't edit it to make this pass.
@Suite struct TypeScriptExchanges {
    struct Exchange: Decodable {
        struct Raw: Decodable {
            var type: String
            var body: String
        }
        struct Answer: Decodable {
            var status: Int
            var headers: [String: String]
            var body: String
        }
        struct LogLine: Decodable, Equatable {
            var level: String
            var msg: String
            var ip: String?
            var reason: String?
            var scope: String?
        }
        /// Text, or a list when the field is sent more than once.
        enum Field: Decodable {
            case one(String)
            case many([String])

            init(from decoder: any Decoder) throws {
                let value = try decoder.singleValueContainer()
                if let one = try? value.decode(String.self) {
                    self = .one(one)
                } else {
                    self = .many(try value.decode([String].self))
                }
            }

            var values: [String] {
                switch self {
                case .one(let value): [value]
                case .many(let values): values
                }
            }
        }

        var name: String
        var method: String
        var path: String
        var query: [String: Field]?
        var form: [String: Field]?
        var headers: [String: String]?
        var ip: String?
        var icloud: String?
        var save: [String: String]?
        var repeatCount: Int
        var advanceMs: Double
        var response: Answer
        var logs: [LogLine]
        /// The step's line, for the `json` and `raw` bodies, which are read as they were written.
        var line: Data = Data()

        enum CodingKeys: String, CodingKey {
            case name, method, path, query, form, headers, ip, icloud, save, advanceMs, response, logs
            case repeatCount = "repeat"
        }
    }

    static func load() throws -> [Exchange] {
        let file = RepoPaths.package.appending(path: "Tests/Fixtures/OAuthServer/exchanges.jsonl")
        return try String(contentsOf: file, encoding: .utf8).split(separator: "\n").map { line in
            var exchange = try JSONDecoder().decode(Exchange.self, from: Data(line.utf8))
            exchange.line = Data(line.utf8)
            return exchange
        }
    }

    /// Headers the HTTP layer adds or that depend on it, which the fixture leaves out too.
    static let ignoredHeaders: Set<String> = ["date", "connection", "etag", "content-length", "keep-alive"]

    static func sealed(_ text: String) -> String {
        text.replacing(/[A-Za-z0-9_-]{80,}/, with: "<sealed>")
    }

    @Test func everyAnswerIsTheTypeScriptServers() async throws {
        let exchanges = try Self.load()
        #expect(exchanges.count >= 140)
        let harness = try Harness(extraRedirectURIs: ["https://app.example.com/cb?tenant=a+b&x=%7E"])
        var saved: [String: String] = [:]
        var moved = 0.0
        var everything = ""

        func fill(_ text: String) -> String {
            var text = text
            for (name, value) in saved {
                text = text.replacingOccurrences(
                    of: "{{basic:\(name)}}", with: Data("\(value):unused".utf8).base64EncodedString())
                text = text.replacingOccurrences(of: "{{\(name)}}", with: value)
            }
            return text
        }
        func encode(_ fields: [String: Exchange.Field]?, order: [String]) -> String {
            guard let fields else { return "" }
            // The order of fields doesn't change an answer, but keep the file's so a failure reads the same.
            let names =
                order.filter { fields[$0] != nil } + fields.keys.filter { !order.contains($0) }.sorted()
            return Harness.encode(
                names.flatMap { name in (fields[name]?.values ?? []).map { (name, fill($0)) } })
        }

        for exchange in exchanges {
            harness.clock.advance(exchange.advanceMs / 1000)
            moved += exchange.advanceMs / 1000
            if let answer = exchange.icloud.flatMap(FakeICloud.Answer.init(rawValue:)) {
                harness.icloud.answer = answer
            }

            let object = try JSONSerialization.jsonObject(with: exchange.line) as? [String: Any] ?? [:]
            var headers = (exchange.headers ?? [:]).map { (name: $0.key, value: fill($0.value)) }
            var body = Data()
            if exchange.form != nil {
                headers.append((name: "Content-Type", value: "application/x-www-form-urlencoded"))
                body = Data(encode(exchange.form, order: []).utf8)
            } else if let json = object["json"] {
                headers.append((name: "Content-Type", value: "application/json"))
                body = try JSONSerialization.data(withJSONObject: json)
            } else if let raw = object["raw"] as? [String: String] {
                headers.append((name: "Content-Type", value: raw["type"] ?? ""))
                body = Data((raw["body"] ?? "").utf8)
            }
            let request = OAuthRequest(
                method: exchange.method,
                path: exchange.path,
                query: encode(exchange.query, order: []),
                headers: headers,
                body: body,
                clientKey: exchange.ip ?? "127.0.0.1"
            )
            #expect(harness.server.handles(path: exchange.path), "\(exchange.name)")

            for _ in 0..<exchange.repeatCount { _ = await harness.server.handle(request) }
            _ = harness.logs.take()
            let answered = await harness.server.handle(request)

            // A path that isn't answered here is the app's 404.
            let response =
                answered
                ?? OAuthResponse(
                    status: 404,
                    headers: [(name: "Content-Type", value: "application/json; charset=utf-8")],
                    body: Data(#"{"error":"Not found"}"#.utf8)
                )

            for (name, source) in exchange.save ?? [:] {
                do {
                    switch source {
                    case "html": saved[name] = try Harness.hiddenRequest(response)
                    case "location": saved[name] = try Harness.locationParameter(response, "code")
                    default: saved[name] = try Harness.json(response, source)
                    }
                } catch {
                    Issue.record("\(exchange.name): \(error)")
                }
            }

            #expect(response.status == exchange.response.status, "\(exchange.name)")

            var got: [String: String] = [:]
            for header in response.headers where !Self.ignoredHeaders.contains(header.name.lowercased()) {
                got[header.name.lowercased()] = Self.sealed(header.value)
            }
            var expected = exchange.response.headers
            // The TypeScript request limits run on the real clock, which the script doesn't move.
            // Once the script's clock has moved, the seconds left differ, and once it has moved
            // past a window, so does the count.
            if moved > 0 {
                got["ratelimit-reset"] = nil
                expected["ratelimit-reset"] = nil
            }
            if moved >= 900 {
                got["ratelimit-remaining"] = nil
                expected["ratelimit-remaining"] = nil
            }
            #expect(got == expected, "\(exchange.name)")

            if exchange.method != "HEAD" {
                #expect(Self.sealed(response.text) == exchange.response.body, "\(exchange.name)")
            }

            let lines = harness.logs.take()
            everything += lines.map { "\($0.message) \($0.fields)" }.joined()
            let logged = lines.map { line in
                Exchange.LogLine(
                    level: line.level,
                    msg: line.message,
                    ip: line.fields["ip"],
                    reason: line.fields["reason"],
                    scope: line.fields["scope"]
                )
            }
            #expect(logged == exchange.logs, "\(exchange.name)")
        }

        // Through all of that, nothing secret was logged.
        let logged = harness.logs.text + everything
        #expect(!logged.isEmpty)
        for secret in [FakeICloud.appleID, FakeICloud.password, "other@icloud.com", "wrong"] + saved.values {
            #expect(!logged.contains(secret))
        }
    }
}

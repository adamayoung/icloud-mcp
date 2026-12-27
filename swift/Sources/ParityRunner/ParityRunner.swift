import Foundation

/// Test-only: answers one JSON request per line on stdin with one JSON reply per line on stdout,
/// so the Node runner can compare the Swift and TypeScript implementations. Never in the server
/// image. `docs/parity.md` describes the protocol and the operations.
@main
enum ParityRunner {
    static func main() async throws {
        while let line = readLine() {
            let request = Data(line.utf8)
            let header = try JSONDecoder().decode(Header.self, from: request)
            var reply = try await answer(request, header)
            reply.append(UInt8(ascii: "\n"))
            // Written straight away: the other side waits for this reply before it asks again.
            try FileHandle.standardOutput.write(contentsOf: reply)
        }
    }

    private static func answer(_ request: Data, _ header: Header) async throws -> Data {
        guard let operation = operations.first(where: { $0.name == header.op }) else {
            return try encode(Unsupported(id: header.id))
        }
        do {
            return try await operation.answer(request)
        } catch {
            // Never what the TypeScript side answers, so it shows up as a difference that says why.
            return try encode(Reply(id: header.id, output: ["unexpectedError": String(describing: error)]))
        }
    }
}

/// One operation of `test/parity/operations.ts`, answered by the Swift code.
struct Operation: Sendable {
    let name: String
    let answer: @Sendable (Data) async throws -> Data

    /// The runner tells `null` and a missing key apart, and a synthesized `Encodable` leaves `nil`
    /// out, so an output with nullable fields has to encode them itself.
    init<Input: Decodable & SendableMetatype, Output: Encodable & SendableMetatype>(
        _ name: String,
        _ body: @escaping @Sendable (Input) async throws -> Output
    ) {
        self.name = name
        answer = { data in
            let request = try JSONDecoder().decode(Request<Input>.self, from: data)
            return try await encode(Reply(id: request.id, output: body(request.input)))
        }
    }
}

private struct Header: Decodable {
    let id: String
    let op: String
}

private struct Request<Input: Decodable>: Decodable {
    let id: String
    let input: Input
}

private struct Reply<Output: Encodable>: Encodable {
    let id: String
    let output: Output
}

private struct Unsupported: Encodable {
    let id: String
    let unsupported = true
}

private func encode(_ reply: some Encodable) throws -> Data {
    let encoder = JSONEncoder()
    encoder.outputFormatting = .withoutEscapingSlashes
    return try encoder.encode(reply)
}

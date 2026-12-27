import Foundation
import HTTPTypes
import Hummingbird
import JSONKit

extension Response {
    static func json(
        _ status: HTTPResponse.Status, _ body: JSON, type: String = "application/json; charset=utf-8"
    ) -> Response {
        Response(
            status: status,
            headers: [.contentType: type],
            body: ResponseBody(byteBuffer: ByteBuffer(string: body.text))
        )
    }

    /// An error that is answered before, or instead of, the MCP SDK.
    static func rpcError(_ status: HTTPResponse.Status, _ code: Int, _ message: String, id: JSON = .null)
        -> Response
    {
        .json(
            status,
            ["jsonrpc": "2.0", "error": ["code": .int(code), "message": .string(message)], "id": id]
        )
    }

    func adding(_ name: HTTPField.Name, _ value: String) -> Response {
        var copy = self
        copy.headers[name] = value
        return copy
    }
}

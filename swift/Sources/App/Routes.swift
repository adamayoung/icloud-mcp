import Hummingbird

/// The server's version, shown by `/healthz`. It tracks `version` in the repo's `package.json`
/// while both servers exist; a test fails when they differ.
enum ServerVersion {
    static let current = "0.1.0"
}

/// Every route the server answers.
func makeRouter() -> Router<BasicRequestContext> {
    let router = Router()
    router.get("healthz") { _, _ in healthResponse() }
    return router
}

/// The same compact JSON the TypeScript server sends, which the App Service health check and the
/// availability test both read: `{"status":"ok","version":"…"}`.
func healthResponse() -> Response {
    let body = #"{"status":"ok","version":"\#(ServerVersion.current)"}"#
    return Response(
        status: .ok,
        headers: [.contentType: "application/json; charset=utf-8"],
        body: ResponseBody(byteBuffer: ByteBuffer(string: body))
    )
}

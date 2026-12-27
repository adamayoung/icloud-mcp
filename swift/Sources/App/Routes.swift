import Hummingbird

/// The server's version, shown by `/healthz`. It tracks `version` in the repo's `package.json`
/// while both servers exist; a test fails when they differ.
enum ServerVersion {
    static let current = "0.1.0"
}

/// The commit the image was built from. `swift/Dockerfile` bakes it in as `BUILD_COMMIT`, so it names
/// the image that is running and not what the app was last told to run. Anything but a hex commit id
/// is ignored.
func buildCommit(_ environment: [String: String]) -> String? {
    guard let commit = environment["BUILD_COMMIT"], commit.wholeMatch(of: /[0-9a-f]{7,40}/) != nil else {
        return nil
    }
    return commit
}

/// Every route the server answers.
func makeRouter(commit: String? = nil) -> Router<BasicRequestContext> {
    let router = Router()
    router.get("healthz") { _, _ in healthResponse(commit: commit) }
    return router
}

/// The same compact JSON the TypeScript server sends, which the App Service health check and the
/// availability test both read: `{"status":"ok","version":"…"}`. An image built with its commit adds
/// `"commit":"…"`, which the staging deploy waits for.
func healthResponse(commit: String? = nil) -> Response {
    let commitField = commit.map { #","commit":"\#($0)""# } ?? ""
    let body = #"{"status":"ok","version":"\#(ServerVersion.current)"\#(commitField)}"#
    return Response(
        status: .ok,
        headers: [.contentType: "application/json; charset=utf-8"],
        body: ResponseBody(byteBuffer: ByteBuffer(string: body))
    )
}

import ICloudCore
import ICloudMail
import JSONKit
import MCPToolKit

extension ToolContext {
    /// A connection check succeeds as a tool even when iCloud rejects the credentials, so the
    /// rejection has to be reported here.
    func reportRejection(in steps: [DiagnosisStep]) {
        if steps.contains(where: \.credentialsRejected) { reportAuthFailure() }
    }
}

extension DiagnosisStep {
    fileprivate var json: JSON {
        [
            "step": JSON(step),
            "ok": JSON(ok),
            "ms": JSON(Int((elapsed / .milliseconds(1)).rounded())),
            "detail": detail.map { JSON($0) },
            "error": error.map { JSON($0) },
        ]
    }
}

extension MailDiagnosis {
    var json: JSONObject {
        [
            "ok": JSON(ok),
            "host": JSON(host),
            "port": JSON(port),
            "tls": true,
            "authenticated": JSON(authenticated),
            "steps": .array(steps.map(\.json)),
            "capabilities": JSON((server?.capabilities ?? []).sorted()),
            "server": server.map {
                ["name": JSON($0.name), "vendor": JSON($0.vendor), "version": JSON($0.version)]
            } ?? .null,
        ]
    }
}

extension DAVDiagnosis {
    func json(service: String) -> JSON {
        [
            "service": JSON(service),
            "ok": JSON(ok),
            "host": JSON(host),
            "homeHost": JSON(homeHost),
            "steps": .array(steps.map(\.json)),
        ]
    }
}

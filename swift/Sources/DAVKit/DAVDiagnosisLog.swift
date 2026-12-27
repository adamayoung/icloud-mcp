public import ICloudCore

/// Records the steps of a connection check, with how long each took.
public struct DiagnosisLog: Sendable {
    public private(set) var steps: [DiagnosisStep] = []

    public init() {}

    /// Runs one step. Nil means it failed, which is recorded in our own words plus a status, never
    /// upstream text.
    public mutating func step<Value>(
        _ name: String,
        detail: (Value) -> String? = { _ in nil },
        _ work: () async throws -> Value
    ) async -> Value? {
        let clock = ContinuousClock()
        let start = clock.now
        do {
            let value = try await work()
            steps.append(
                DiagnosisStep(step: name, ok: true, elapsed: clock.now - start, detail: detail(value)))
            return value
        } catch {
            let rejected = (error as? ICloudError) == .authenticationRejected
            steps.append(
                DiagnosisStep(
                    step: name,
                    ok: false,
                    elapsed: clock.now - start,
                    error: Self.describe(error),
                    credentialsRejected: rejected
                ))
            return nil
        }
    }

    private static func describe(_ error: any Error) -> String {
        switch error as? ICloudError {
        case .authenticationRejected: "iCloud rejected the Apple ID or app-specific password"
        case .notFound: "HTTP 404"
        case .unavailable(let upstream): upstream.status.map { "HTTP \($0)" } ?? "Request failed"
        default: "Request failed"
        }
    }
}

/// What a write does to one optional field: leave it as it is, clear it, or set it.
public enum Change<Value: Sendable & Equatable>: Sendable, Equatable {
    case keep
    case clear
    case set(Value)

    /// The value after the change, given the value before it.
    public func applied(to current: Value?) -> Value? {
        switch self {
        case .keep: current
        case .clear: nil
        case .set(let value): value
        }
    }

    public var isKeep: Bool { self == .keep }
}

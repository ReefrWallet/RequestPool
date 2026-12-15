/// Who is served first. ``critical`` precedes everything; the rest share by weight.
public struct Priority: Hashable, Sendable {
    public static let critical = Priority(name: "critical", weight: nil)

    public let name: String
    /// Relative share of a rate scope's cost; `nil` for ``critical``.
    let weight: Double?

    public static func weighted(_ name: String, _ weight: Double) -> Priority {
        precondition(weight.isFinite && weight > 0)
        return Priority(name: name, weight: weight)
    }

    private init(name: String, weight: Double?) {
        self.name = name
        self.weight = weight
    }

    package var isCritical: Bool {
        weight == nil
    }
}
